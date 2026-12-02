#!/usr/bin/env python3
"""
ReserveGauge activity recorder.

Called by Claude Code hooks (and, indirectly, by the Codex notify wrapper) to
record that a tool started or finished working. Writes a tiny state file the
ReserveGauge menu-bar app watches.

Usage:
    reservegauge-activity.py <tool> <state>

  <tool>   one of: claude | codex
  <state>  one of: working | done

It writes <AppSupport>/ReserveGauge/activity/<tool>.json:
    {"state": "working"|"done", "ts": <epoch seconds>}

For Claude, when the hook payload on stdin carries a `session_id`, it ALSO
writes a per-session file so the app can count concurrent Claude sessions:
    <AppSupport>/ReserveGauge/activity/claude-sessions/<session_id>.json
    {"state": "working"|"done", "ts": <epoch seconds>}

Design rules:
  - Never crash the caller: all work is wrapped in try/except and we exit 0.
  - Never write anything beyond the small state files.
"""

import json
import os
import sys
import time
import tempfile

HOME = os.path.expanduser("~")
BASE = os.path.join(HOME, "Library", "Application Support", "ReserveGauge")
ACTIVITY = os.path.join(BASE, "activity")
CLAUDE_SESSIONS = os.path.join(ACTIVITY, "claude-sessions")

VALID_TOOLS = ("claude", "codex")
VALID_STATES = ("working", "done")

# Allow only safe session-id characters so the path can't escape the dir.
SESSION_ID_OK = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")


def _write_record(path, state):
    payload = {"state": state, "ts": time.time()}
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


def write_state(tool, state):
    os.makedirs(ACTIVITY, exist_ok=True)
    _write_record(os.path.join(ACTIVITY, tool + ".json"), state)


def write_session_state(session_id, state):
    if not session_id:
        return
    sid = "".join(c for c in session_id if c in SESSION_ID_OK)
    if not sid:
        return
    os.makedirs(CLAUDE_SESSIONS, exist_ok=True)
    _write_record(os.path.join(CLAUDE_SESSIONS, sid + ".json"), state)


def drain_stdin():
    """Read Claude Code's hook JSON payload from stdin (best-effort).

    Claude Code pipes a JSON object to hook commands; consuming it stops a
    UserPromptSubmit/Stop hook blocking on a full pipe. Returns the parsed
    object, or None when there is nothing parseable.
    """
    try:
        if sys.stdin.isatty():
            return None
        raw = sys.stdin.read()
    except Exception:
        return None
    if not raw:
        return None
    try:
        obj = json.loads(raw)
        return obj if isinstance(obj, dict) else None
    except Exception:
        return None


def main(payload):
    if len(sys.argv) < 3:
        return
    tool = sys.argv[1].strip().lower()
    state = sys.argv[2].strip().lower()
    if tool not in VALID_TOOLS or state not in VALID_STATES:
        return
    write_state(tool, state)
    # Per-session Claude tracking, when the hook payload carries a session_id.
    if tool == "claude" and payload is not None:
        write_session_state(payload.get("session_id"), state)


if __name__ == "__main__":
    # Drain stdin first so we both consume the pipe and recover the session_id.
    payload = drain_stdin()
    try:
        main(payload)
    except Exception:
        pass
    sys.exit(0)

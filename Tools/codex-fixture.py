"""Synthetic stdio protocol only. No credentials, local sessions or networking."""
import json
import os
import sys
import time

mode = os.environ["RG_TRANSPORT_FIXTURE_MODE"]
if mode == "stderr":
    # More than the pipe's buffer: an undrained stderr stalls before initialize.
    sys.stderr.write("synthetic diagnostic\n" * 60000)
    sys.stderr.flush()

def emit(value):
    data = (json.dumps(value, ensure_ascii=False) + "\n").encode()
    if mode == "fragments":
        for offset in range(0, len(data), 7):
            sys.stdout.buffer.write(data[offset:offset + 7])
            sys.stdout.buffer.flush()
            time.sleep(0.001)
    else:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()

payload = {"rateLimits": {"limitId": "codex", "limitName": "Synthetic 🚀",
    "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1900000000}}}
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    if method == "initialize":
        if mode == "closed-stdin":
            # The server can lose its read end while the client still has queued
            # writes. Its stdout remains usable until termination.
            os.close(sys.stdin.fileno())
            emit({"id": request["id"], "result": {"userAgent": "fixture"}})
            time.sleep(0.1)
            emit({"method": "account/rateLimits/updated", "params": payload})
            time.sleep(0.1)
            sys.exit(0)
        emit({"id": request["id"], "result": {"userAgent": "fixture"}})
    elif method == "account/rateLimits/read":
        if mode == "invalid":
            for invalid in [None, True, 4, "malformed"]:
                emit({"method": "account/rateLimits/updated", "params": invalid})
        emit({"id": request["id"], "result": payload})
        if mode == "restart":
            sys.exit(0)
    elif method == "account/read":
        emit({"id": request["id"], "result": {}})

"""Exercise production Swift storage and the Python bridge with synthetic files."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

DRIVER, ROOT = Path(sys.argv[1]), Path(sys.argv[2])
sys.argv = [sys.argv[0]]
BRIDGE = Path(__file__).resolve().parents[1] / "Sources/ReserveGauge/Scripts/reservegauge-claude-statusline-bridge.py"
spec = importlib.util.spec_from_file_location("bridge_under_test", BRIDGE)
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)
PAYLOAD = {"model": {"id": "synthetic"}, "rate_limits": {"five_hour": {"used_percentage": 20}}}


class StorageLockTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(self.work.cleanup)
        self.base = Path(self.work.name)
        self.target = self.base / "snapshots.ndjson"
        self.target.touch()
        bridge.BASE = str(self.base)
        bridge.SNAPSHOTS = str(self.target)
        bridge.META = str(self.base / "claude-meta.json")
        bridge.LOG = str(self.base / "bridge.log")

    def run_driver(self, action, *args):
        return subprocess.run([str(DRIVER), str(self.target), action, *map(str, args)],
                              capture_output=True, text=True, timeout=10, check=True)

    def start_driver(self, action, *args):
        ready = Path(str(self.target) + ".ready")
        ready.unlink(missing_ok=True)
        p = subprocess.Popen([str(DRIVER), str(self.target), action, *map(str, args)],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        def finish():
            if p.poll() is None:
                p.kill()
            p.communicate(timeout=5)
        self.addCleanup(finish)
        deadline = time.monotonic() + 5
        while not ready.exists():
            if p.poll() is not None or time.monotonic() > deadline:
                self.fail("storage driver did not become ready")
            time.sleep(0.005)
        return p

    def rows(self):
        return [json.loads(line) for line in self.target.read_text().splitlines()]

    def lock(self):
        handle = open(str(self.target) + ".lock", "a")
        self.addCleanup(handle.close)
        fcntl.flock(handle, fcntl.LOCK_EX)
        return handle

    def test_swift_append_waits_for_bridge_lock_before_opening_file(self):
        held = self.lock()
        p = self.start_driver("append")
        time.sleep(0.05)
        self.assertEqual(self.target.read_bytes(), b"", "append must wait for the shared protocol lock")
        self.assertIsNone(p.poll())
        fcntl.flock(held, fcntl.LOCK_UN)
        p.communicate(timeout=5)
        self.assertEqual(p.returncode, 0)
        self.assertEqual(len(self.rows()), 1)

    def test_bridge_does_not_block_statusline_indefinitely_or_write_through_lock(self):
        held = self.lock()
        started = time.monotonic()
        with self.assertRaises(TimeoutError):
            bridge.write_snapshots(PAYLOAD)
        self.assertLess(time.monotonic() - started, 1.5)
        self.assertEqual(self.target.read_bytes(), b"")
        fcntl.flock(held, fcntl.LOCK_UN)
        self.assertEqual(bridge.write_snapshots(PAYLOAD), 1)
        self.assertEqual(len(self.rows()), 1)

    def test_maintenance_never_rewrites_while_bridge_holds_lock(self):
        bridge.write_snapshots(PAYLOAD)
        before = self.target.read_bytes()
        inode = self.target.stat().st_ino
        held = self.lock()
        for action in ["compact", "prune"]:
            self.run_driver(action)
            self.assertEqual(self.target.read_bytes(), before)
            self.assertEqual(self.target.stat().st_ino, inode)
        fcntl.flock(held, fcntl.LOCK_UN)

    def test_partial_tail_is_never_discarded_by_maintenance(self):
        bridge.write_snapshots(PAYLOAD)
        with open(self.target, "ab") as f:
            f.write(b'{"provider":"claude"')
        before = self.target.read_bytes()
        for action in ["compact", "prune"]:
            self.run_driver(action)
            self.assertEqual(self.target.read_bytes(), before)

    def test_unknown_rows_survive_while_known_history_is_maintained(self):
        bridge.write_snapshots(PAYLOAD)
        valid = self.target.read_bytes()
        row = self.rows()[0]
        future = {**row, "provider": "future-provider"}
        old = {**row, "id": "11111111-1111-1111-1111-111111111111",
               "timestamp": "2001-01-01T00:00:00Z"}
        old_bytes = json.dumps(old).encode() + b"\n"
        for unknown in [json.dumps(future).encode() + b"\n", b'{ "unknown": "row" }\r\n',
                        b'not-json\n', b'\xffinvalid-utf8\n']:
            before = old_bytes + valid + valid + unknown
            for action in ["compact", "prune"]:
                self.target.write_bytes(before)
                self.run_driver(action)
                after = self.target.read_bytes()
                self.assertTrue(after.endswith(unknown), "opaque row bytes must survive unchanged")
                known = [json.loads(line) for line in after[:-len(unknown)].splitlines()]
                self.assertEqual(len(known), 1 if action == "compact" else 2)
                self.assertTrue(all(r["id"].lower() == row["id"].lower() for r in known), "old known history must be pruned")
                self.run_driver(action)
                again = self.target.read_bytes()
                self.assertTrue(again.endswith(unknown))
                self.assertEqual(again.count(unknown), 1, "opaque rows must not multiply")
                self.assertEqual([json.loads(line) for line in again[:-len(unknown)].splitlines()], known)
                self.run_driver("append")
                self.assertIn("COUNT=" + str(len(known) + 1), self.run_driver("read").stdout)

    def test_retained_known_rows_keep_unknown_fields_and_original_bytes(self):
        bridge.write_snapshots(PAYLOAD)
        row = self.rows()[0]
        row["futureField"] = {"nested": [1, "future"]}
        retained = json.dumps(row, separators=(", ", ": ")).encode() + b"\r\n"
        for action in ["compact", "prune"]:
            self.target.write_bytes(retained)
            self.run_driver(action)
            self.assertEqual(self.target.read_bytes(), retained)
            self.run_driver(action)
            self.assertEqual(self.target.read_bytes(), retained)

    def test_legacy_installed_bridge_defers_destructive_maintenance(self):
        bridge.write_snapshots(PAYLOAD)
        bridge.write_snapshots(PAYLOAD)
        before = self.target.read_bytes()
        installed = self.base / BRIDGE.name
        installed.write_text("# older bridge without snapshot lock support\n")
        for action in ["compact", "prune"]:
            self.run_driver(action)
            self.assertEqual(self.target.read_bytes(), before)
        installed.write_bytes(BRIDGE.read_bytes())
        self.run_driver("compact")
        self.assertEqual(len(self.rows()), 1, "repairing the bridge enables safe maintenance")

    def test_concurrent_bridge_and_swift_appends_survive_repeated_compaction(self):
        p = self.start_driver("append", 80)
        for i in range(16):
            payload = {**PAYLOAD, "model": {"id": "synthetic-" + str(i)}}
            self.assertEqual(bridge.write_snapshots(payload), 1)
            self.run_driver("compact")
        p.communicate(timeout=5)
        self.assertEqual(p.returncode, 0)
        rows = self.rows()
        self.assertEqual(len(rows), 96)
        self.assertEqual(len({r["id"] for r in rows}), 96)

    def test_lock_inode_survives_atomic_rewrite_and_reset(self):
        bridge.write_snapshots(PAYLOAD)
        lock = Path(str(self.target) + ".lock")
        self.assertTrue(lock.exists())
        inode = lock.stat().st_ino
        self.run_driver("compact")
        self.assertEqual(lock.stat().st_ino, inode)
        self.run_driver("reset")
        self.assertEqual(lock.stat().st_ino, inode)
        self.assertEqual(self.target.read_bytes(), b"")
        bridge.write_snapshots(PAYLOAD)
        self.assertIn("COUNT=1", self.run_driver("read").stdout)


unittest.main(verbosity=2)

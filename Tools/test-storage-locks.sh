#!/bin/bash
# Isolated cross-process tests: no app, provider, user data or network access.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
mkdir -p "${RG_TEST_SCRATCH:-$root/.build}"
work="$(mktemp -d "${RG_TEST_SCRATCH:-$root/.build}/storage-locks.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tmp" "$work/modules" "$work/data"
export TMPDIR="$work/tmp/"
swiftc -swift-version 5 -module-cache-path "$work/modules" \
  Sources/ReserveGauge/Models/ProviderModels.swift \
  Sources/ReserveGauge/Models/UsageSnapshot.swift \
  Sources/ReserveGauge/Utilities/JSONLines.swift \
  Sources/ReserveGauge/Storage/SnapshotStore.swift \
  Tools/storage-lock-tests.swift -o "$work/storage-driver"
python3 -B Tools/storage-lock-tests.py "$work/storage-driver" "$work/data"

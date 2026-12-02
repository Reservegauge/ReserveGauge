#!/bin/bash
# Compile the actual transport against a synthetic CLI, never the installed Codex.
set -euo pipefail
ulimit -c 0
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
mkdir -p "${RG_TEST_SCRATCH:-$root/.build}"
work="$(mktemp -d "${RG_TEST_SCRATCH:-$root/.build}/codex-transport.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/modules" "$work/tmp"
export TMPDIR="$work/tmp/"
printf '#!%s\n' "$(command -v python3)" > "$work/codex-fixture"
cat Tools/codex-fixture.py >> "$work/codex-fixture"
chmod +x "$work/codex-fixture"
swiftc -swift-version 5 -module-cache-path "$work/modules" \
  Sources/ReserveGauge/Models/ProviderModels.swift \
  Sources/ReserveGauge/Models/UsageSnapshot.swift \
  Sources/ReserveGauge/Utilities/JSONLines.swift \
  Sources/ReserveGauge/Providers/Codex/CodexRateLimitModels.swift \
  Sources/ReserveGauge/Providers/Codex/CodexAppServerClient.swift \
  Sources/ReserveGauge/Providers/Codex/CodexProcessManager.swift \
  Tools/codex-transport-tests.swift -o "$work/transport-tests"
failed=0
for mode in normal stderr fragments invalid restart closed-stdin; do
  RG_TRANSPORT_FIXTURE_MODE="$mode" "$work/transport-tests" "$work/codex-fixture" "$mode" || {
    result=$?
    printf 'FAIL · %s transport exited with status %s\n' "$mode" "$result"
    failed=1
  }
done
swiftc -swift-version 5 -module-cache-path "$work/modules" \
  Sources/ReserveGauge/Models/ProviderModels.swift \
  Sources/ReserveGauge/Models/UsageSnapshot.swift \
  Sources/ReserveGauge/Utilities/JSONLines.swift \
  Sources/ReserveGauge/Providers/Codex/CodexRateLimitModels.swift \
  Sources/ReserveGauge/Providers/Codex/CodexAppServerClient.swift \
  Tools/codex-client-tests.swift -o "$work/client-tests"
"$work/client-tests" || failed=1
exit "$failed"

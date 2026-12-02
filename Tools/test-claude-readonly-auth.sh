#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p "${RG_TEST_SCRATCH:-/private/tmp/jlw-agent/reservegauge-readonly-auth}"
scratch=$(mktemp -d "${RG_TEST_SCRATCH:-/private/tmp/jlw-agent/reservegauge-readonly-auth}/test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
cat Sources/ReserveGauge/Providers/Claude/ClaudeOAuthUsage.swift Tools/claude-readonly-auth-tests.swift > "$scratch/ClaudeOAuthUsage.swift"
swiftc -parse-as-library Sources/ReserveGauge/Models/ProviderModels.swift Sources/ReserveGauge/Models/UsageSnapshot.swift Sources/ReserveGauge/Models/ClaudeExtraUsage.swift Sources/ReserveGauge/Utilities/JSONLines.swift Sources/ReserveGauge/Providers/Claude/ClaudeAccountIdentity.swift "$scratch/ClaudeOAuthUsage.swift" -o "$scratch/test"
sandbox-exec -p '(version 1)(allow default)(deny network*)(deny file-read* (subpath "/Users"))(deny process-exec (require-not (literal "'"$scratch"'/test")))' "$scratch/test"

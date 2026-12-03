#!/bin/bash
# Compile only the local snapshot/forecast code; no app launch or dependencies.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
mkdir -p "${RG_TEST_SCRATCH:-.build}"
work="$(mktemp -d "${RG_TEST_SCRATCH:-$root/.build}/core-regressions.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tmp" "$work/modules" "$work/data"
export TMPDIR="$work/tmp/"

swiftc -swift-version 5 -module-cache-path "$work/modules" \
  Sources/ReserveGauge/Models/ProviderModels.swift \
  Sources/ReserveGauge/Models/UsageSnapshot.swift \
  Sources/ReserveGauge/Providers/ProviderProtocol.swift \
  Sources/ReserveGauge/Views/ProviderConnectionPresentation.swift \
  Sources/ReserveGauge/Models/ForecastModels.swift \
  Sources/ReserveGauge/Utilities/JSONLines.swift \
  Sources/ReserveGauge/Utilities/NumberFormatting.swift \
  Sources/ReserveGauge/Utilities/TimeFormatting.swift \
  Sources/ReserveGauge/Forecasting/BurnRateCalculator.swift \
  Sources/ReserveGauge/Forecasting/RecentQuotaForecast.swift \
  Sources/ReserveGauge/Forecasting/ForecastEngine.swift \
  Sources/ReserveGauge/Forecasting/RecommendationEngine.swift \
  Sources/ReserveGauge/Forecasting/ScenarioEngine.swift \
  Tools/shared-forecast-tests.swift \
  Tools/scenario-regression-tests.swift \
  Sources/ReserveGauge/Storage/SnapshotStore.swift \
  Tools/core-regression-tests.swift \
  -o "$work/core-regressions"
"$work/core-regressions" "$work/data"

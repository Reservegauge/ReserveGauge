# Shared forecast cases

`cases.json` holds forecast cases that both apps must pass, so the Mac and Windows forecasts cannot drift apart.
`generate.py` writes it. Expected values there are worked out in closed form from the Mac's Smart forecast
rules (v1.0.135), not by running either app. Edit `generate.py`, run `python Fixtures/forecast/generate.py`, and
commit both files.

## Format

- `now`: the moment every case is forecast at.
- `readings`: `[minutesAgo, usedPercent, resetInMinutes, windowDurationMins, lowConfidence]`, times relative to `now`.
  Treat them as one provider's readings; 300-minute windows are five-hour, 10,080 are weekly.
- `expect`:
  - `status`: one of noData, safe, watch, risky, limitLikely or limited.
  - `basis`:
    - `pace`: the burn-rate forecast.
    - `usualPattern`: the 14-day quota pattern.
    - `recentDailyPace`: the conservative last-day choice.
  - `projectedUsed`: used percent at reset.
  - `runOutInHours`: null when the projection doesn't reach the limit before reset.
  - `confidence` and `evidenceDays`: where given.
  - Compare numbers within `tolerance`.
- `macPending`: historical marker from the Windows handoff for a case that failed on Mac v1.0.135. The Mac runner executes it unconditionally.

## Status

- Windows: all cases pass in `windows/ReserveGauge.Tests` (run `dotnet run -c Release --project windows/ReserveGauge.Tests`).
- Mac: run `bash Tools/test-core.sh` or the full `bash Tools/test-offline.sh` gate. The runner exercises the same Smart forecast selection as the dashboard. Status, basis, projection, run-out, confidence and evidence use the shared expectations.
- The one-minute 1% tick reproduced a false At risk result on Mac v1.0.135: 205% projected usage and a run-out in 75 minutes. The shared expectation is 62.5% projected usage and no run-out.
- When reviewing the Mac backtest, require at least 24 checkpoints across three finished windows before treating a method as a candidate. Compare it with the live forecast ledger before changing any default.

## Windows follow-ups

- Windows keeps readings for 14 days (hourly after two), so a weekly backtest can never see 3 finished windows. Port the Mac's `ForecastLedger` (a few forecast checkpoints per window, settled at reset, kept 90 days) to build evidence going forward.
- Early in a weekly window, Windows projects from the pace since the window opened, where the Mac weights by hours you actually use, from local token history. Port that once the backtest shows it is closer.

"""Writes cases.json: shared forecast cases for the Mac and Windows test suites.

Expected values are worked out here in closed form from the rules of the Mac's
Smart forecast (ForecastEngine, BurnRateCalculator, RecentQuotaForecast and the
AppState composition, v1.0.135), not by running either app's code, so both
implementations are checked against the same independent answers.

Run: python Fixtures/forecast/generate.py
"""
import json
import math
from pathlib import Path

NOW = "2026-12-02T12:00:00Z"
WEEK = 10_080
FIVE_HOURS = 300


def reading(minutes_ago, used, reset_in_minutes, window=WEEK, low=False):
    """[minutesAgo, usedPercent, resetInMinutes (from now), windowDurationMins, lowConfidence 0/1]"""
    return [round(minutes_ago, 6), round(used, 9), reset_in_minutes, window, 1 if low else 0]


def short(minutes_ago, used):
    return reading(minutes_ago, used, 3 * 60, FIVE_HOURS)


def weekly(minutes_ago, used, reset_in_minutes=5 * 1_440):
    return reading(minutes_ago, used, reset_in_minutes)


# The usual pattern integrates exp(lambda * t) over each observed interval (t in seconds, now = 0).
LAMBDA = math.log(2) / (7 * 86_400)


def weight(from_hours, to_hours):
    return (math.exp(LAMBDA * to_hours * 3_600) - math.exp(LAMBDA * from_hours * 3_600)) / LAMBDA


# An earlier weekly window at 1 point an hour that reset 48 hours ago, then this window
# (opened 48 hours ago, resets in 5 days) at 0.25 an hour: 12% used now.
EARLIER = [reading(h * 60, 20 + (120 - h), -48 * 60) for h in range(49, 121)]
EARLIER_LOW = [reading(h * 60, 20 + (120 - h), -48 * 60, low=True) for h in range(49, 121)]
SLOW_NOW = [weekly(h * 60, (48 - h) * 0.25) for h in range(0, 49)]
pattern_rate = (1.0 * weight(-120, -49) + 0.25 * weight(-48, 0)) / (weight(-120, -49) + weight(-48, 0))
pattern_end = 12 + pattern_rate * 120

# The last 24 hours climb from 6% to 67%: about 2.54 points an hour, out in 33 / 2.54 hours.
FAST_NOW = [weekly(h * 60, 6 + (24 - h) * (61 / 24) if h <= 24 else (48 - h) * 0.25) for h in range(0, 49)]

# Flat at 50%, a correction to 40% after a gap of more than a day, then back to 50%.
REBOUND = ([reading(h * 60, 50, 3 * 1_440) for h in range(40, 97)]
           + [reading(10 * 60, 40, 3 * 1_440)]
           + [reading(h * 60, 50, 3 * 1_440) for h in range(0, 10)])


def case(name, readings, rule, status, projected=None, basis="pace", run_out_hours=None, confidence=None,
         evidence_days=None, mac_pending=None):
    expect = {"status": status, "basis": basis}
    if projected is not None:
        expect["projectedUsed"] = round(projected, 9)
    expect["runOutInHours"] = None if run_out_hours is None else round(run_out_hours, 9)
    if confidence is not None:
        expect["confidence"] = confidence
    if evidence_days is not None:
        expect["evidenceDays"] = evidence_days
    entry = {"name": name, "rule": rule, "readings": readings, "expect": expect}
    if mac_pending:
        entry["macPending"] = mac_pending
    return entry


cases = [
    case("five-hour one-minute tick", [short(1, 24), short(0, 25)],
         "A burn rate needs readings 15 minutes apart, so the pace is 25% over the 2 hours the window has been open.",
         "safe", 25 + 25 / 2 * 3,
         mac_pending="The Mac extrapolates readings 36 seconds apart (60 points an hour here, limit likely)."),
    case("five-hour last hour first", [short(240, 0), short(120, 10), short(30, 20), short(0, 30)],
         "The last hour's 20 points an hour wins over longer spans: 30 + 20 x 3 = 90, which is Watch for a short window.",
         "watch", 90),
    case("five-hour limit likely", [short(30, 60), short(0, 90)],
         "60 points an hour leaves 10 minutes: under an hour and before the reset.",
         "limitLikely", 90 + 60 * 3, run_out_hours=10 / 60),
    case("weekly pace since the window opened", [weekly(1_200, 20), weekly(0, 22)],
         "Under two days of history: 22% over the 48 hours since the window opened, projected over 120 more.",
         "safe", 22 + 22 / 48 * 120),
    case("weekly fast burn", [weekly(60, 40), weekly(0, 50)],
         "50% in 48 hours runs out in 48 more, before the reset in 120.",
         "risky", 50 + 50 / 48 * 120, run_out_hours=48),
    case("usual pattern", EARLIER + SLOW_NOW,
         "Two windows' deltas, a seven-day half-life integrated over each interval; the reset interval is skipped. "
         "A weekly projection under 95% is On track.",
         "safe", pattern_end, basis="usualPattern", confidence="medium", evidence_days=5),
    case("low-confidence readings are not evidence", EARLIER_LOW + SLOW_NOW,
         "Only this window's steady 0.25 an hour counts: 12 + 0.25 x 120.",
         "safe", 12 + 0.25 * 120, basis="usualPattern", confidence="medium", evidence_days=2),
    case("under two observed days", [r for r in SLOW_NOW if r[0] <= 36 * 60],
         "36 hours of readings is not a pattern; pace since the window opened is 0.25 an hour.",
         "safe", 12 + 0.25 * 120),
    case("correction then rebound", REBOUND,
         "Only progress beyond the previous high counts, so flat usage stays at 50%.",
         "safe", 50, basis="usualPattern"),
    case("recent daily pace runs out sooner", EARLIER + FAST_NOW,
         "A sustained last day that runs out before the usual pattern replaces it.",
         "risky", 67 + 61 / 24 * 120, basis="recentDailyPace", run_out_hours=33 / (61 / 24), confidence="medium"),
]

document = {
    "about": "Shared forecast cases for the Mac and Windows apps. Generated by generate.py; edit that, not this file.",
    "now": NOW,
    "readingFormat": ["minutesAgo", "usedPercent", "resetInMinutes", "windowDurationMins", "lowConfidence"],
    "tolerance": 1e-6,
    "cases": cases,
}

out = Path(__file__).with_name("cases.json")
with out.open("w", encoding="utf-8", newline="\n") as f:
    f.write("{\n")
    head = [f'  {json.dumps(k)}: {json.dumps(document[k])}' for k in ("about", "now", "readingFormat", "tolerance")]
    f.write(",\n".join(head) + ',\n  "cases": [\n')
    blocks = []
    for c in cases:
        rows = ",\n".join("      " + json.dumps(r) for r in c["readings"])
        fields = [f'    "name": {json.dumps(c["name"])}', f'    "rule": {json.dumps(c["rule"])}']
        if "macPending" in c:
            fields.append(f'    "macPending": {json.dumps(c["macPending"])}')
        fields.append(f'    "expect": {json.dumps(c["expect"])}')
        fields.append(f'    "readings": [\n{rows}\n    ]')
        blocks.append("  {\n" + ",\n".join(fields) + "\n  }")
    f.write(",\n".join(blocks) + "\n  ]\n}\n")
print(f"wrote {out} with {len(cases)} cases")

import Foundation

private struct SharedForecastCases: Decodable {
    let now: Date
    let tolerance: Double
    let cases: [Case]

    struct Case: Decodable {
        let name: String
        let readings: [[Double]]
        let expect: Expected
    }

    struct Expected: Decodable {
        let status: ForecastStatus
        let basis: String
        let projectedUsed: Double?
        let runOutInHours: Double?
        let confidence: SourceConfidence?
        let evidenceDays: Int?
    }
}

func sharedForecastChecks(_ check: (String, Bool) -> Void) throws {
    let url = URL(fileURLWithPath: "Fixtures/forecast/cases.json")
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let suite = try decoder.decode(SharedForecastCases.self, from: Data(contentsOf: url))
    check("shared Smart forecast cases are present", !suite.cases.isEmpty)

    func nearly(_ actual: Double?, _ expected: Double?) -> Bool {
        guard let actual, let expected else { return actual == nil && expected == nil }
        return abs(actual - expected) <= suite.tolerance
    }

    for fixture in suite.cases {
        let now = suite.now
        let readings = fixture.readings.compactMap { row -> UsageSnapshot? in
            guard row.count == 5, [300, 10_080].contains(row[3]), [0, 1].contains(row[4]) else { return nil }
            return UsageSnapshot(provider: .codex, timestamp: now.addingTimeInterval(-row[0] * 60),
                                 windowKind: row[3] == 300 ? .fiveHour : .sevenDay, usedPercent: row[1],
                                 resetAt: now.addingTimeInterval(row[2] * 60), windowDurationMins: row[3],
                                 source: "shared-forecast-fixture", sourceConfidence: row[4] == 1 ? .low : .high)
        }
        guard let window = readings.first?.windowKind, readings.count == fixture.readings.count,
              readings.allSatisfy({ $0.windowKind == window }) else {
            check("shared forecast: invalid readings in \(fixture.name)", false)
            continue
        }
        let got = ForecastEngine.selection(provider: .codex, window: window, snapshots: readings,
                                           basis: .smart, now: now).forecast
        let basis = got.usesRecentDailyPace ? "recentDailyPace" : (got.baselineEvidenceStart == nil ? "pace" : "usualPattern")
        let expect = fixture.expect
        var mismatches: [String] = []
        if got.status != expect.status { mismatches.append("status \(got.status.rawValue), expected \(expect.status.rawValue)") }
        if basis != expect.basis { mismatches.append("basis \(basis), expected \(expect.basis)") }
        if let projected = expect.projectedUsed, !nearly(got.projectedUsedAtReset, projected) {
            mismatches.append("projected \(String(describing: got.projectedUsedAtReset)), expected \(projected)")
        }
        let runOut = got.runOutAt.map { $0.timeIntervalSince(now) / 3600 }
        if !nearly(runOut, expect.runOutInHours) {
            mismatches.append("run-out \(String(describing: runOut)), expected \(String(describing: expect.runOutInHours))")
        }
        if let confidence = expect.confidence, got.confidence != confidence { mismatches.append("confidence \(got.confidence.rawValue)") }
        if let days = expect.evidenceDays, got.baselineEvidenceLabel != "Based on usage across \(days) \(days == 1 ? "day" : "days")" {
            mismatches.append("evidence \(got.baselineEvidenceLabel ?? "absent"), expected \(days) days")
        }
        let detail = mismatches.isEmpty ? "" : " (\(mismatches.joined(separator: ", ")))"
        check("shared forecast: \(fixture.name)\(detail)", mismatches.isEmpty)
    }
}

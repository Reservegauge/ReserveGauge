import Foundation

// Test-only filesystem/logger adapters. The actual SnapshotStore, JSON decoder
// and forecast engine are compiled unchanged by test-core.sh. Never initialise
// app state, providers, credentials, preferences or the user's real data store.
enum LocalFileStore {
    static let baseDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    static var snapshotsURL: URL { baseDirectory.appendingPathComponent("snapshots.ndjson") }
    static func ensureDirectories() {
        try! FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }
}

final class AppLogger {
    static let shared = AppLogger()
    func error(_ message: String) { print("TEST LOG · \(message)") }
}

@main
enum CoreRegressionTests {
    static func main() throws {
        var checks = 0
        var failures = 0
        func check(_ name: String, _ passed: Bool) {
            checks += 1
            if !passed { failures += 1 }
            print("\(passed ? "PASS" : "FAIL") · \(name)")
        }
        try sharedForecastChecks(check)
        scenarioRegressionChecks(check)
        // Evidence labels describe the actual span, not a fixed 14-day promise.
        var evidence = ForecastEngine.forecast(provider: .codex, window: .sevenDay,
                                              snapshots: [], basis: .smart, now: Date())
        check("missing evidence has no history label", evidence.baselineEvidenceLabel == nil)
        let evidenceEnd = Date(timeIntervalSince1970: 1_800_000_000)
        evidence.baselineEvidenceEnd = evidenceEnd
        for (hours, expected) in [(336.0, "14 days"), (60.0, "3 days"), (12.0, "1 day")] {
            evidence.baselineEvidenceStart = evidenceEnd.addingTimeInterval(-hours * 3600)
            check("history label reflects \(hours) hour span",
                  evidence.baselineEvidenceLabel == "Based on usage across \(expected)")
        }
        evidence.baselineEvidenceStart = evidenceEnd.addingTimeInterval(1)
        check("invalid evidence has no history label", evidence.baselineEvidenceLabel == nil)
        // Contract: every provider selects the higher eligible Smart projection;
        // exclusions protect short bursts, resets, stale data and quota identity.
        let forecastNow = Date(timeIntervalSince1970: 1_800_000_000)
        for provider in Provider.allCases {
            let window: WindowKind = [.grok, .copilot].contains(provider) ? .monthly : .sevenDay
            let reset = forecastNow.addingTimeInterval(5 * 86400)
            let duration: Double = window == .monthly ? 43200 : 10080
            func observation(_ age: TimeInterval, _ used: Double) -> UsageSnapshot {
                UsageSnapshot(provider: provider, timestamp: forecastNow.addingTimeInterval(-age),
                              windowKind: window, usedPercent: used, resetAt: reset,
                              windowDurationMins: duration, source: "synthetic-conservative")
            }
            let daily = [observation(86400, 7), observation(43200, 14), observation(0, 22)]
            var usual = ForecastEngine.forecast(provider: provider, window: window,
                                               snapshots: daily, basis: .smart, now: forecastNow)
            usual.projectedUsedAtReset = 60
            usual.projectedRemainingAtReset = 40
            usual.status = .safe
            let selected = ForecastEngine.conservative(usual, snapshots: daily, now: forecastNow)
            check("\(provider.rawValue) cautious headline reflects sustained daily quota burn",
                  selected.projectedUsedAtReset == 97 && selected.usualProjectedUsedAtReset == 60 && selected.usesRecentDailyPace)
            check("\(provider.rawValue) chart and warning match cautious projection",
                  selected.projectedCurve?.last?.usedPercent == 97 && selected.status == .watch && selected.runOutAt == nil)
            let advice = RecommendationEngine.recommendations(for: [.init(provider: provider, fiveHour: nil,
                                                                         longWindow: selected, pace: nil, snapshot: nil)])
            check("\(provider.rawValue) advice names the actual quota period",
                  advice.first?.message.contains(window == .monthly ? "monthly" : "weekly") == true)
            let exhausting = [observation(86400, 2), observation(0, 22)]
            let risk = ForecastEngine.conservative(usual, snapshots: exhausting, now: forecastNow)
            check("\(provider.rawValue) cap crossing agrees with run-out and chart",
                  risk.status == .risky && risk.limitBeforeReset && risk.runOutAt.map { $0 < reset } == true
                    && risk.projectedCurve?.last?.usedPercent == risk.projectedUsedAtReset)
            var worseUsual = usual
            worseUsual.projectedUsedAtReset = 120
            worseUsual.status = .risky
            check("\(provider.rawValue) recent pace never hides a worse usual estimate",
                  ForecastEngine.conservative(worseUsual, snapshots: daily, now: forecastNow).projectedUsedAtReset == 120)
            var hot = usual
            hot.currentUsedPercent = 80
            hot.projectedUsedAtReset = 150
            hot.runOutAt = forecastNow.addingTimeInterval(2 * 86400)
            let hotter = ForecastEngine.conservative(hot, snapshots: [observation(86400, 40), observation(0, 80)], now: forecastNow)
            check("\(provider.rawValue) earlier crossing wins when both forecasts exceed 140%",
                  hotter.usesRecentDailyPace && hotter.runOutAt == forecastNow.addingTimeInterval(43200))
            hot.runOutAt = forecastNow.addingTimeInterval(3600)
            check("\(provider.rawValue) front-loaded usual curve beats a higher but later recent endpoint",
                  !ForecastEngine.conservative(hot, snapshots: [observation(86400, 40), observation(0, 80)], now: forecastNow).usesRecentDailyPace)
            let burst = [observation(3600, 2), observation(0, 22)]
            check("\(provider.rawValue) brief burst cannot set a daily forecast",
                  ForecastEngine.conservative(usual, snapshots: burst, now: forecastNow) == usual)
            check("\(provider.rawValue) stale observations cannot set a daily forecast",
                  ForecastEngine.conservative(usual, snapshots: daily, now: forecastNow.addingTimeInterval(7200)) == usual)
            var other = daily[0]
            other.limitId = "another-quota"
            // Claude aggregate aliases intentionally share one quota; model-scoped
            // limits use a different window kind and never enter this series.
            if provider != .claude {
                check("\(provider.rawValue) another quota cannot supply the daily anchor",
                      ForecastEngine.conservative(usual, snapshots: [other, daily.last!], now: forecastNow) == usual)
            }
            var resetReading = daily[0]
            resetReading.resetAt = reset.addingTimeInterval(-7 * 86400)
            check("\(provider.rawValue) previous reset cannot supply the daily anchor",
                  ForecastEngine.conservative(usual, snapshots: [resetReading, daily.last!], now: forecastNow) == usual)
            var low = daily[0]
            low.sourceConfidence = .low
            check("\(provider.rawValue) low-confidence observations cannot supply the anchor",
                  ForecastEngine.conservative(usual, snapshots: [low, daily.last!], now: forecastNow) == usual)
            var manual = usual
            manual.basis = .last1h
            check("\(provider.rawValue) explicit time basis stays selected",
                  ForecastEngine.conservative(manual, snapshots: daily, now: forecastNow) == manual)
        }

        // Recent quota contract: current partial cycles count; older quiet weeks cannot dilute a recent increase.
        let recentNow = Date(timeIntervalSince1970: 1_800_000_000)
        func recentFixture(_ provider: Provider, _ monthly: Bool = false) -> [UsageSnapshot] {
            let duration = monthly ? 30.0 : 7.0
            func cumulative(_ day: Double) -> Double { day <= -7 ? day : -7 + 4 * (day + 7) }
            return (-28...0).map { index in
                let day = Double(index) / 2
                let origin = monthly ? -25.0 : -2.0
                let cycleStart = origin + floor((day - origin) / duration) * duration
                return UsageSnapshot(provider: provider, timestamp: recentNow.addingTimeInterval(day * 86400),
                    windowKind: monthly ? .monthly : .sevenDay,
                    usedPercent: cumulative(day) - cumulative(cycleStart),
                    resetAt: recentNow.addingTimeInterval((cycleStart + duration) * 86400),
                    windowDurationMins: duration * 1440, source: "recent-fixture", sourceConfidence: .high)
            }
        }
        for provider in Provider.allCases {
            let samples = recentFixture(provider)
            let estimate = RecentQuotaForecast.project(current: samples.last!, snapshots: samples, now: recentNow)
            check("\(provider.rawValue) recent 14-day quota baseline weights newest seven days twice as much", abs((estimate?.projectedUsedAtReset ?? -1) - 23) < 0.01)
        }
        let recentSamples = recentFixture(.codex)
        let recentCurrent = recentSamples.last!
        var accountCurrent = recentCurrent
        accountCurrent.limitId = "codex"
        check("legacy unlabelled account quota continues after Codex starts returning the account ID",
              abs((RecentQuotaForecast.project(current: accountCurrent, snapshots: recentSamples, now: recentNow)?.projectedUsedAtReset ?? -1) - 23) < 0.01)
        let recentExpected = RecentQuotaForecast.project(current: recentCurrent, snapshots: recentSamples, now: recentNow)
        check("quota evidence dates reflect the clipped 14-day observations", recentExpected?.evidenceStart == recentNow.addingTimeInterval(-14 * 86400) && recentExpected?.evidenceEnd == recentNow)
        let corrected = (0...6).map { index -> UsageSnapshot in
            var reading = recentCurrent
            reading.timestamp = recentNow.addingTimeInterval(Double(index - 6) * 43200)
            reading.resetAt = recentNow.addingTimeInterval(3 * 86400)
            reading.usedPercent = index == 4 ? 30 : 80
            return reading
        }
        check("a corrected quota returning to the same high is not another 50 points of burn",
              RecentQuotaForecast.project(current: corrected.last!, snapshots: corrected, now: recentNow)?.projectedUsedAtReset == 80)
        let monthlySamples = recentFixture(.copilot, true)
        check("partial monthly cycle provides recent quota baseline", abs((RecentQuotaForecast.project(current: monthlySamples.last!, snapshots: monthlySamples, now: recentNow)?.projectedUsedAtReset ?? -1) - 61) < 0.01)
        check("old data cannot resurrect a stale pattern", RecentQuotaForecast.project(current: recentCurrent, snapshots: recentSamples.map { var s = $0; s.timestamp = s.timestamp.addingTimeInterval(-30 * 86400); return s }, now: recentNow) == nil)
        check("duplicate observations cannot weight busy polling more heavily", RecentQuotaForecast.project(current: recentCurrent, snapshots: recentSamples + recentSamples, now: recentNow)?.projectedUsedAtReset == recentExpected?.projectedUsedAtReset)
        check("model switches do not change quota baseline", RecentQuotaForecast.project(current: recentCurrent, snapshots: recentSamples.enumerated().map { var s = $0.element; s.modelId = "model-\($0.offset)"; return s }, now: recentNow)?.projectedUsedAtReset == recentExpected?.projectedUsedAtReset)
        check("brief burst cannot supply longer-term history", RecentQuotaForecast.project(current: recentCurrent, snapshots: Array(recentSamples.suffix(3)), now: recentNow) == nil)
        check("sparse gaps are not counted as observed idle time", RecentQuotaForecast.project(current: recentCurrent, snapshots: [recentSamples[0], recentCurrent], now: recentNow) == nil)
        var staleRecent = recentCurrent; staleRecent.timestamp = recentNow.addingTimeInterval(-7200)
        check("stale latest reading cannot supply recent quota pattern", RecentQuotaForecast.project(current: staleRecent, snapshots: recentSamples, now: recentNow) == nil)
        var lowRecent = recentCurrent; lowRecent.sourceConfidence = .low
        check("low confidence current quota cannot supply pattern", RecentQuotaForecast.project(current: lowRecent, snapshots: recentSamples, now: recentNow) == nil)
        check("other quota history cannot enter recent baseline", RecentQuotaForecast.project(current: recentCurrent, snapshots: recentSamples.map { var s = $0; s.limitId = "other"; return s }, now: recentNow) == nil)
        let claudeRecent = recentFixture(.claude)
        let aliased = claudeRecent.enumerated().map { var s = $0.element; if $0.offset.isMultiple(of: 2) { s.limitId = "claude-sevenDay" } else { s.limitName = "sevenDay" }; return s }
        check("Claude aggregate aliases still share recent baseline", abs((RecentQuotaForecast.project(current: claudeRecent.last!, snapshots: aliased, now: recentNow)?.projectedUsedAtReset ?? -1) - 23) < 0.01)
        var scopedClaude = claudeRecent.last!
        scopedClaude.limitId = "claude-sonnet"
        check("scoped Claude quota does not match aggregate quota", !RecentQuotaForecast.sameQuota(scopedClaude, as: claudeRecent.last!))
        var secondScopedClaude = scopedClaude
        secondScopedClaude.limitId = "claude-opus"
        check("different scoped Claude limits remain separate", !RecentQuotaForecast.sameQuota(scopedClaude, as: secondScopedClaude))
        check("identical scoped Claude limit remains comparable", RecentQuotaForecast.sameQuota(scopedClaude, as: scopedClaude))
        let futurePollution = recentSamples.map { var s = $0; s.timestamp = s.timestamp.addingTimeInterval(30 * 86400); s.usedPercent = 100; return s }
        check("future readings cannot change baseline", RecentQuotaForecast.project(current: recentCurrent, snapshots: recentSamples + futurePollution, now: recentNow)?.projectedUsedAtReset == recentExpected?.projectedUsedAtReset)
        let present = ProviderConnection(connected: true, hint: "")
        let authFailure = ProviderHealth(state: .error, detail: "sign-in expired", lastUpdate: nil, lastError: "HTTP 401")
        for provider in [Provider.claude, .grok, .copilot] {
            let result = ProviderConnectionPresentation.resolve(provider: provider, connection: present,
                health: authFailure, snapshots: [], demoMode: false)
            check("\(provider.rawValue) authentication error cannot claim connection success", !result.isSuccess)
            let sample = ProviderConnectionPresentation.resolve(provider: provider, connection: present,
                health: nil, snapshots: [], demoMode: true)
            check("\(provider.rawValue) demo cannot claim a real connection", sample.text == "Sample data" && !sample.isSuccess)
        }
        let fm = FileManager.default
        let now = Date(timeIntervalSince1970: 1_788_782_400)
        let cliFound = ProviderConnection(connected: true, hint: "")
        let starting = ProviderHealth(state: .connected, detail: "app-server running", lastUpdate: nil, lastError: nil)
        let waiting = ProviderConnectionPresentation.resolve(provider: .codex, connection: cliFound,
                                                             health: starting, snapshots: [], demoMode: false)
        check("Codex CLI without quota is waiting, not a successful connection",
              waiting.text == "Codex CLI found · waiting for limits" && !waiting.isSuccess)
        let quota = UsageSnapshot(provider: .codex, timestamp: now, windowKind: .fiveHour,
                                  usedPercent: 0, source: "codex.app-server")
        let receiving = ProviderHealth(state: .connected, detail: "1 windows", lastUpdate: now, lastError: nil)
        let failed = ProviderHealth(state: .error, detail: "app-server error", lastUpdate: nil, lastError: "fixture")
        func codexStatus(_ health: ProviderHealth?, _ snapshots: [UsageSnapshot], demo: Bool = false) -> ProviderConnectionPresentation {
            ProviderConnectionPresentation.resolve(provider: .codex, connection: cliFound,
                                                   health: health, snapshots: snapshots, demoMode: demo)
        }
        check("a first real zero-percent quota is successful", codexStatus(receiving, [quota]).isSuccess)
        let stale = codexStatus(failed, [quota])
        check("a later error retains the reading but removes success",
              stale.text == "Limits unavailable · last reading retained" && !stale.isSuccess)
        check("a quota recovery restores the success label", codexStatus(receiving, [quota]).text == "Quota reading received")
        check("startup cannot treat a saved reading as current success", !codexStatus(starting, [quota]).isSuccess)
        check("a connected health flag without quota cannot prove success", !codexStatus(receiving, []).isSuccess)
        var sampleQuota = quota
        sampleQuota.source = "demo"
        check("sample snapshots cannot prove a provider reading", !codexStatus(receiving, [sampleQuota]).isSuccess)
        check("demo mode cannot claim a real quota connection", codexStatus(receiving, [quota], demo: true).text == "Sample data")
        check("an initial fetch error gives a next step", codexStatus(failed, []).text == "Limits unavailable · check Codex")
        let missingCLI = ProviderConnection(connected: false, hint: "Install the Codex CLI and sign in.")
        let missing = ProviderConnectionPresentation.resolve(provider: .codex, connection: missingCLI,
                                                             health: nil, snapshots: [], demoMode: false)
        check("missing Codex preserves the installation instruction", missing.text == missingCLI.hint && !missing.isSuccess)
        let checking = ProviderConnectionPresentation.resolve(provider: .codex, connection: nil,
                                                              health: nil, snapshots: [], demoMode: false)
        check("unprobed Codex remains checking", checking.text == "Checking…" && !checking.isSuccess)
        let claude = ProviderConnectionPresentation.resolve(provider: .claude, connection: cliFound,
                                                            health: nil, snapshots: [], demoMode: false)
        check("Claude bridge waits for quota without claiming a reading",
              claude.text == "Claude connected · waiting for limits" && !claude.isSuccess)
        let claudeHint = ProviderConnection(connected: false, hint: "Open Claude Code and sign in, then tap Connect Claude.")
        check("Claude setup action is preserved", ProviderConnectionPresentation.resolve(
            provider: .claude, connection: claudeHint, health: nil, snapshots: [], demoMode: false).text == claudeHint.hint)
        for provider in [Provider.claude, .grok, .copilot] {
            let reading = UsageSnapshot(provider: provider, timestamp: now, windowKind: .monthly,
                                        usedPercent: 35, source: "provider.fixture")
            let healthy = ProviderHealth(state: .connected, detail: "quota received", lastUpdate: now, lastError: nil)
            let good = ProviderConnectionPresentation.resolve(provider: provider, connection: present,
                health: healthy, snapshots: [reading], demoMode: false)
            check("\(provider.rawValue) real reading restores successful connection", good.isSuccess && good.text == "Quota reading received")
            let retained = ProviderConnectionPresentation.resolve(provider: provider, connection: present,
                health: authFailure, snapshots: [reading], demoMode: false)
            check("\(provider.rawValue) retained reading after failure is explicit", !retained.isSuccess && retained.text.contains("last reading retained"))
            let unavailable = ProviderConnectionPresentation.resolve(provider: provider, connection: present,
                health: ProviderHealth(state: .unavailable, detail: "Sign in again", lastUpdate: nil, lastError: nil),
                snapshots: [], demoMode: false)
            check("\(provider.rawValue) unavailable health supplies next action", !unavailable.isSuccess && unavailable.text == "Sign in again")
            let pending = ProviderConnectionPresentation.resolve(provider: provider, connection: present,
                health: nil, snapshots: [], demoMode: false)
            check("\(provider.rawValue) credential alone waits for limits", !pending.isSuccess && pending.text.contains("waiting for limits"))
        }
        let noGauge = ProviderConnectionPresentation.resolve(provider: .copilot, connection: present,
            health: ProviderHealth(state: .idle, detail: "Premium requests unlimited", lastUpdate: now, lastError: nil),
            snapshots: [], demoMode: false, unavailableQuotaReason: "Premium requests unlimited")
        check("a successful Copilot no-quota response is connected with its reason", noGauge.isSuccess && noGauge.text == "Premium requests unlimited")
        let failedNoGauge = ProviderConnectionPresentation.resolve(provider: .copilot, connection: present,
            health: authFailure, snapshots: [], demoMode: false, unavailableQuotaReason: "Premium requests unlimited")
        check("a later auth failure overrides no-quota connection success", !failedNoGauge.isSuccess)
        func snapshot(_ used: Double, at timestamp: Date? = nil) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, timestamp: timestamp ?? now,
                          windowKind: .fiveHour, usedPercent: used,
                          resetAt: now.addingTimeInterval(3600),
                          windowDurationMins: 300, source: "core-regression")
        }
        func line(_ value: UsageSnapshot) throws -> Data {
            Data((try JSONLines.encodeLine(value) + "\n").utf8)
        }
        func url(_ name: String) -> URL { LocalFileStore.baseDirectory.appendingPathComponent(name) }
        func append(_ data: Data, to destination: URL) throws {
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        }

        let a = snapshot(10), b = snapshot(20), c = snapshot(30)
        let aLine = try line(a), bLine = try line(b), cLine = try line(c)
        let split = bLine.count / 2

        let coldURL = url("cold-partial.ndjson")
        try (aLine + bLine.prefix(split)).write(to: coldURL)
        let cold = SnapshotStore(url: coldURL)
        check("cold read retains the complete row before a partial tail", cold.all() == [a])
        try append(Data(bLine.dropFirst(split)), to: coldURL)
        check("cold partial row is recovered when its write completes", cold.all() == [a, b])
        check("unchanged reads do not duplicate completed rows", cold.all() == [a, b])

        let partialURL = url("only-partial.ndjson")
        try Data(bLine.prefix(split)).write(to: partialURL)
        let partial = SnapshotStore(url: partialURL)
        check("an incomplete first row is not published", partial.all().isEmpty)
        try append(Data(bLine.dropFirst(split)), to: partialURL)
        check("an incomplete first row is recovered", partial.all() == [b])

        let noNewlineURL = url("no-newline.ndjson")
        try Data(aLine.dropLast()).write(to: noNewlineURL)
        let noNewline = SnapshotStore(url: noNewlineURL)
        check("a cold read waits for the NDJSON record delimiter", noNewline.all().isEmpty)
        try append(Data("\n".utf8), to: noNewlineURL)
        check("a completed delimiter publishes exactly one row", noNewline.all() == [a])

        let warmURL = url("warm-partial.ndjson")
        try aLine.write(to: warmURL)
        let warm = SnapshotStore(url: warmURL)
        check("warm cache starts with one row", warm.all() == [a])
        try append(Data(bLine.prefix(split)), to: warmURL)
        check("warm cache ignores a partial append", warm.all() == [a])
        try append(Data(bLine.dropFirst(split)) + cLine, to: warmURL)
        check("warm cache recovers a completed tail and following row", warm.all() == [a, b, c])

        var unicode = b
        unicode.modelDisplayName = "model 🚀"
        let unicodeLine = try line(unicode)
        guard let emoji = unicodeLine.range(of: Data("🚀".utf8)) else { fatalError("missing fixture emoji") }
        let unicodeSplit = emoji.lowerBound + 2
        let unicodeURL = url("unicode-partial.ndjson")
        try (aLine + unicodeLine.prefix(unicodeSplit)).write(to: unicodeURL)
        let unicodeStore = SnapshotStore(url: unicodeURL)
        check("partial UTF-8 cannot hide preceding complete rows", unicodeStore.all() == [a])
        try append(Data(unicodeLine.dropFirst(unicodeSplit)), to: unicodeURL)
        check("a split UTF-8 sequence is recovered intact", unicodeStore.all() == [a, unicode])

        let replacedURL = url("replacement.ndjson")
        try aLine.write(to: replacedURL)
        let replaced = SnapshotStore(url: replacedURL)
        check("replacement fixture is cached", replaced.all() == [a])
        try (bLine + cLine).write(to: replacedURL, options: .atomic)
        check("a larger atomic replacement is not mistaken for an append", replaced.all() == [b, c])
        replaced.reset()
        check("reset invalidates the cached history", replaced.all().isEmpty)
        replaced.append(a)
        check("append after reset starts a new history", replaced.all() == [a])

        let sameSizeURL = url("same-size-replacement.ndjson")
        check("equal-size replacement fixtures have equal byte counts", aLine.count == bLine.count)
        try aLine.write(to: sameSizeURL)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: sameSizeURL.path)
        let sameSize = SnapshotStore(url: sameSizeURL)
        check("equal-size replacement fixture is cached", sameSize.all() == [a])
        try bLine.write(to: sameSizeURL, options: .atomic)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: sameSizeURL.path)
        check("inode replacement invalidates even identical size and mtime", sameSize.all() == [b])
        try fm.removeItem(at: sameSizeURL)
        check("removed history clears the cache", sameSize.all().isEmpty)
        try cLine.write(to: sameSizeURL)
        check("recreated history is read from its beginning", sameSize.all() == [c])

        let readOnlyURL = url("read-only.ndjson")
        try aLine.write(to: readOnlyURL)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnlyURL.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: readOnlyURL.path) }
        if access(readOnlyURL.path, W_OK) != 0 {
            SnapshotStore(url: readOnlyURL).append(b)
            check("a failed append must never replace existing history", try Data(contentsOf: readOnlyURL) == aLine)
        } else {
            print("SKIP · read-only append test requires an unprivileged user")
        }

        let latestURL = url("latest.ndjson")
        var otherProvider = c
        otherProvider.provider = .claude
        var otherWindow = c
        otherWindow.windowKind = .sevenDay
        let older = snapshot(5, at: now.addingTimeInterval(-60))
        let latest = SnapshotStore(url: latestURL)
        latest.append([a, otherProvider, b, older, otherWindow])
        check("latest lookup filters provider/window and breaks timestamp ties by last row",
              latest.latest(provider: .codex, window: .fiveHour) == b)
        check("latest lookup returns nil for an absent series",
              latest.latest(provider: .grok, window: .monthly) == nil)
        latest.prune(retentionDays: 0)
        check("pruning invalidates the cached history", latest.all().isEmpty)

        let compactURL = url("compact.ndjson")
        let compact = SnapshotStore(url: compactURL)
        let recent = snapshot(15, at: Date().addingTimeInterval(-60))
        var duplicate = recent
        duplicate.timestamp = recent.timestamp.addingTimeInterval(1)
        compact.append([recent, duplicate])
        check("compaction fixture contains both rows", compact.all().count == 2)
        compact.compact(retentionDays: 1)
        check("compaction keeps one content-equivalent row", compact.all().map(\.id) == [recent.id])
        compact.append(c)
        check("incremental reads continue after compaction", compact.all().map(\.id) == [recent.id, c.id])

        func forecast(resetIn seconds: TimeInterval, used: Double = 70) -> ForecastResult {
            var first = snapshot(used - 40, at: now.addingTimeInterval(-3600))
            var last = snapshot(used)
            first.resetAt = now.addingTimeInterval(seconds)
            last.resetAt = first.resetAt
            return ForecastEngine.forecast(provider: .codex, window: .fiveHour,
                                           snapshots: [first, last], basis: .last1h, now: now)
        }
        let uncapped = forecast(resetIn: 14400, used: 80)
        check("80% used at 40pp/h reaches quota in 30m on the four-hour chart",
              uncapped.runOutAt == now.addingTimeInterval(1800) &&
              uncapped.estimatedTimeToLimit == 1800 && uncapped.projectedCurve?.last?.usedPercent == 240)
        let curve = [ForecastCurvePoint(date: now, usedPercent: 20),
                     ForecastCurvePoint(date: now.addingTimeInterval(3600), usedPercent: 90),
                     ForecastCurvePoint(date: now.addingTimeInterval(10800), usedPercent: 130)]
        check("nonlinear forecast crosses 30 minutes into its second segment",
              ForecastEngine.runOut(on: curve) == now.addingTimeInterval(5400))
        check("reaching exactly 100 at reset is not an early crossing",
              ForecastEngine.runOut(on: [curve[0], .init(date: curve[1].date, usedPercent: 100)]) == nil)
        var oldLimit = snapshot(80)
        oldLimit.rateLimitReachedType = "limited"
        oldLimit.resetAt = now.addingTimeInterval(-1)
        let expired = ForecastEngine.forecast(provider: .codex, window: .fiveHour, snapshots: [oldLimit], basis: .smart, now: now)
        check("expired cycle is waiting for data even after provider reported limited",
              expired.status == .noData && expired.runOutAt == nil && expired.projectedCurve == nil)
        var flatFirst = snapshot(80, at: now.addingTimeInterval(-3600)), flatLast = snapshot(80)
        flatFirst.resetAt = now.addingTimeInterval(14400)
        flatLast.resetAt = flatFirst.resetAt
        let flat = ForecastEngine.forecast(provider: .codex, window: .fiveHour, snapshots: [flatFirst, flatLast], basis: .last1h, now: now)
        check("flat burn has a chart through reset and no exhaustion time",
              flat.projectedCurve?.map(\.usedPercent) == [80, 80] && flat.runOutAt == nil)
        let safe = forecast(resetIn: 300)
        check("reset in 5m beats exhaustion in 45m", !safe.limitBeforeReset && safe.estimatedTimeToLimit == nil)
        check("reset-before-exhaustion is safe, not limit-likely", safe.status == .safe)
        let watch = forecast(resetIn: 300, used: 85)
        check("near-cap usage retains watch when reset comes first", watch.status == .watch)
        let imminent = forecast(resetIn: 3600)
        check("genuine exhaustion before reset remains limit-likely", imminent.status == .limitLikely && imminent.limitBeforeReset)
        check("exhaustion exactly at reset is not labelled imminent",
              forecast(resetIn: 2700).status != .limitLikely)
        check("already exhausted remains limited", forecast(resetIn: 300, used: 100).status == .limited)

        // A later provider's exhausted quota must survive the dashboard's three-row cap.
        var priorityInputs: [RecommendationEngine.Input] = []
        for provider in Provider.allCases {
            var long = safe
            long.provider = provider
            long.windowKind = provider == .grok || provider == .copilot ? .monthly : .sevenDay
            long.status = provider == .copilot ? .limited : .safe
            long.projectedRemainingAtReset = provider == .copilot ? 0 : 50
            priorityInputs.append(.init(provider: provider, fiveHour: nil, longWindow: long, pace: nil, snapshot: nil))
        }
        let priorityAdvice = RecommendationEngine.recommendations(for: priorityInputs)
        check("limited later provider remains visible before safe advice",
              priorityAdvice.prefix(3).contains { $0.provider == .copilot && $0.status == .limited })
        check("equal priority advice retains provider order",
              priorityAdvice.filter { $0.status == .safe }.map(\.provider) == Provider.allCases.filter { $0 != .copilot })
        for provider in Provider.allCases {
            var exhausted = safe
            exhausted.provider = provider
            exhausted.windowKind = provider == .grok || provider == .copilot ? .monthly : .sevenDay
            exhausted.status = .limited
            exhausted.projectedRemainingAtReset = nil
            let advice = RecommendationEngine.recommendations(for: [
                .init(provider: provider, fiveHour: nil, longWindow: exhausted, pace: nil, snapshot: nil)
            ])
            check("\(provider.rawValue) exhausted quota reports reached even without a projection",
                  advice.contains { $0.status == .limited && $0.message.contains("limit reached") && !$0.message.contains("will run out") })
        }

        var reached = safe
        reached.status = .limited
        reached.resetAt = Date().addingTimeInterval(7200)
        reached.timeUntilReset = 7200
        func reachedAdvice(_ f: ForecastResult) -> [Recommendation] {
            RecommendationEngine.recommendations(for: [.init(provider: .codex, fiveHour: f, longWindow: f, pace: nil, snapshot: nil)])
        }
        let reachedBefore = reachedAdvice(reached)
        reached.timeUntilReset = 7140
        check("limited advice retains identity as its reset countdown decreases",
              reachedAdvice(reached) == reachedBefore)

        // AppState publishes recommendations only when value equality changes.
        // Regenerating IDs for unchanged content defeats that guard on every poll.
        var roomy = safe
        roomy.provider = .claude
        roomy.currentRemainingPercent = 90
        let inputs: [RecommendationEngine.Input] = [
            .init(provider: .codex, fiveHour: imminent, longWindow: watch, pace: nil, snapshot: nil),
            .init(provider: .claude, fiveHour: roomy, longWindow: nil, pace: nil, snapshot: nil),
        ]
        let recommendations = RecommendationEngine.recommendations(for: inputs)
        check("recommendation fixture exercises weekly, imminent and provider advice", recommendations.count == 3)
        check("simultaneously visible recommendations have distinct identities",
              Set(recommendations.map(\.id)).count == recommendations.count)
        let unnecessaryUpdates = (0..<1000).filter { _ in
            RecommendationEngine.recommendations(for: inputs) != recommendations
        }.count
        print("MEASURE · unchanged recommendation refreshes: \(unnecessaryUpdates)/1000 value changes")
        check("unchanged recommendations do not trigger publications", unnecessaryUpdates == 0)
        check("unchanged recommendations retain row identities",
              RecommendationEngine.recommendations(for: inputs).map(\.id) == recommendations.map(\.id))
        var changedAdvice = recommendations[0]
        changedAdvice.message += " Updated."
        check("changed advice still invalidates value equality", changedAdvice != recommendations[0])
        var changedStatus = recommendations[0]
        changedStatus.status = .unknown
        check("changed severity still invalidates value equality", changedStatus != recommendations[0])
        var changedProvider = recommendations[0]
        changedProvider.provider = .copilot
        check("different providers never share an advice identity", changedProvider.id != recommendations[0].id)

        let repeated = RecommendationEngine.recommendations(for: [
            .init(provider: .codex, fiveHour: imminent, longWindow: watch, pace: nil, snapshot: nil),
            .init(provider: .claude, fiveHour: nil, longWindow: watch, pace: nil, snapshot: nil)
        ])
        let grouped = RecommendationEngine.dashboardGroups(for: repeated)
        check("equal Watch actions from two providers become one dashboard row",
              grouped.filter { $0.recommendation.status == .watch }.map(\.providers) == [[.codex, .claude]])
        check("combining Watch actions does not combine or displace imminent advice",
              grouped.first?.recommendation.status == .limitLikely && grouped.first?.providers == [.codex])

        // Antigravity multi-group isolation: per-group SnapshotStore lookup, compaction,
        // and forecast isolation must keep distinct model groups strictly separate.
        do {
            let agStore = SnapshotStore()
            agStore.reset()
            let t0 = Date()
            let reset = t0.addingTimeInterval(6 * 86_400)
            let geminiId = "antigravity:gemini models:weekly"
            let partnerId = "antigravity:claude and gpt models:weekly"
            for i in 0..<4 {
                let ts = t0.addingTimeInterval(Double(i - 3) * 600)
                agStore.append(UsageSnapshot(
                    provider: .antigravity, timestamp: ts, windowKind: .weekly,
                    usedPercent: Double(10 + i * 5), resetAt: reset, windowDurationMins: 10_080,
                    limitId: geminiId, limitName: "Gemini Models",
                    source: "antigravity.cli", sourceConfidence: .high))
                agStore.append(UsageSnapshot(
                    provider: .antigravity, timestamp: ts.addingTimeInterval(30), windowKind: .weekly,
                    usedPercent: 80, resetAt: reset, windowDurationMins: 10_080,
                    limitId: partnerId, limitName: "Claude and GPT models",
                    source: "antigravity.cli", sourceConfidence: .high))
            }
            check("SnapshotStore.latest(limitId:) returns the latest reading per Antigravity group",
                  agStore.latest(provider: .antigravity, window: .weekly, limitId: geminiId)?.usedPercent == 25
                      && agStore.latest(provider: .antigravity, window: .weekly, limitId: partnerId)?.usedPercent == 80)

            let repeatedAgStore = SnapshotStore()
            repeatedAgStore.reset()
            for step in 0..<3 {
                let ts = t0.addingTimeInterval(Double(step) * 30)
                repeatedAgStore.append(UsageSnapshot(
                    provider: .antigravity, timestamp: ts, windowKind: .weekly,
                    usedPercent: 15, resetAt: reset, windowDurationMins: 10_080,
                    limitId: geminiId, limitName: "Gemini Models",
                    source: "antigravity.cli", sourceConfidence: .high))
                repeatedAgStore.append(UsageSnapshot(
                    provider: .antigravity, timestamp: ts.addingTimeInterval(10), windowKind: .weekly,
                    usedPercent: 50, resetAt: reset, windowDurationMins: 10_080,
                    limitId: partnerId, limitName: "Claude and GPT models",
                    source: "antigravity.cli", sourceConfidence: .high))
            }
            repeatedAgStore.compact(retentionDays: 7)
            let compacted = repeatedAgStore.all()
            check("SnapshotStore.compact deduplicates interleaved Antigravity groups independently",
                  compacted.filter { $0.limitId == geminiId }.count == 1
                      && compacted.filter { $0.limitId == partnerId }.count == 1)

            let claudeCompactStore = SnapshotStore()
            claudeCompactStore.reset()
            for step in 0..<2 {
                let ts = t0.addingTimeInterval(Double(step) * 30)
                claudeCompactStore.append(UsageSnapshot(
                    provider: .claude, timestamp: ts, windowKind: .weekly,
                    usedPercent: 12, resetAt: reset, windowDurationMins: 10_080,
                    limitId: "claude-sonnet", source: "claude.oauth", sourceConfidence: .high))
                claudeCompactStore.append(UsageSnapshot(
                    provider: .claude, timestamp: ts.addingTimeInterval(5), windowKind: .weekly,
                    usedPercent: 24, resetAt: reset, windowDurationMins: 10_080,
                    limitId: "claude-opus", source: "claude.oauth", sourceConfidence: .high))
            }
            claudeCompactStore.compact(retentionDays: 7)
            check("SnapshotStore.compact keeps existing interleaved Claude scoped-weekly retention intact",
                  claudeCompactStore.all().count == 4)
            claudeCompactStore.reset()

            let geminiSeries = [
                UsageSnapshot(provider: .antigravity, timestamp: t0.addingTimeInterval(-3600), windowKind: .weekly,
                              usedPercent: 10, resetAt: reset, windowDurationMins: 10_080,
                              limitId: geminiId, limitName: "Gemini Models",
                              source: "antigravity.cli", sourceConfidence: .high),
                UsageSnapshot(provider: .antigravity, timestamp: t0, windowKind: .weekly,
                              usedPercent: 10, resetAt: reset, windowDurationMins: 10_080,
                              limitId: geminiId, limitName: "Gemini Models",
                              source: "antigravity.cli", sourceConfidence: .high)
            ]
            let partnerSpike = UsageSnapshot(
                provider: .antigravity, timestamp: t0.addingTimeInterval(-1800), windowKind: .weekly,
                usedPercent: 95, resetAt: reset, windowDurationMins: 10_080,
                limitId: partnerId, limitName: "Claude and GPT models",
                source: "antigravity.cli", sourceConfidence: .high)
            let isoGemini = ForecastEngine.selection(provider: .antigravity, window: .weekly,
                                                     snapshots: geminiSeries, basis: .smart, now: t0).forecast
            let mixedGemini = ForecastEngine.selection(provider: .antigravity, window: .weekly,
                                                       snapshots: geminiSeries + [partnerSpike], basis: .smart, now: t0).forecast
            check("Antigravity group forecasts keep separate model groups isolated",
                  !RecentQuotaForecast.sameQuota(geminiSeries[0], as: partnerSpike)
                      && isoGemini.currentUsedPercent == 10 && isoGemini == mixedGemini)
            agStore.reset()
        }

        print("\n\(checks - failures)/\(checks) core regression checks passed.")
        exit(failures == 0 ? 0 : 1)
    }
}

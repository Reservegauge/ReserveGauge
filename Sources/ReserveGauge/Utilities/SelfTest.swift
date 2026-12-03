import Foundation

/// CLI diagnostic: `ReserveGauge --selftest` runs the forecast engine over the
/// synthetic demo data and prints results, then exits. Used to verify the
/// engine without driving the menu bar UI.
enum SelfTest {
    static func runIfRequested() {
        if CommandLine.arguments.contains("--bundletest") {
            let name = "reservegauge-claude-statusline-bridge"
            let url = Bundle.main.url(forResource: name, withExtension: "py")
            print("Bundle.main bridge resource: \(url?.path ?? "NOT FOUND")")
            exit(url == nil ? 1 : 0)
        }
        if CommandLine.arguments.contains("--install-claude-bridge") {
            let outcome = ClaudeStatusLineBridgeInstaller.install()
            print(outcome.message)
            print("state: \(outcome.status.state)")
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--verifylicense"),
           CommandLine.arguments.count > i + 1 {
            let key = CommandLine.arguments[i + 1]
            if let email = LicenseManager.verify(key) {
                print("VALID · licensed to \(email)")
            } else {
                print("INVALID · signature did not verify against the embedded public key")
            }
            exit(0)
        }
        if CommandLine.arguments.contains("--logictest") { logicTest() }
        if CommandLine.arguments.contains("--oauthtest") { oauthTest() }
        if CommandLine.arguments.contains("--copilotprobe") { copilotProbe() }
        if CommandLine.arguments.contains("--usagetest") { usageTest() }
        if CommandLine.arguments.contains("--dumpstore") { dumpStore() }
        if CommandLine.arguments.contains("--forecastdebug") { forecastDebug() }
        if CommandLine.arguments.contains("--forecastbacktest") { forecastBacktest() }
        guard CommandLine.arguments.contains("--selftest") else { return }
        let now = Date()
        for provider in Provider.allCases {
            let snaps = DemoProvider.history(for: provider, now: now)
            let windows = Set(snaps.map(\.windowKind))
            print("\n=== \(provider.displayName) ===")
            for window in windows.sorted(by: { $0.rawValue < $1.rawValue }) {
                let series = snaps.filter { $0.windowKind == window }
                let f = ForecastEngine.forecast(provider: provider, window: window,
                                                 snapshots: series, basis: .last1h, now: now)
                print("[\(window.displayName)] used=\(NumberFormatting.percent(f.currentUsedPercent)) " +
                      "burn=\(NumberFormatting.ratePerHour(f.burnRatePercentPerHour)) " +
                      "proj=\(NumberFormatting.percent(f.projectedUsedAtReset)) " +
                      "ttl=\(TimeFormatting.countdown(f.estimatedTimeToLimit)) " +
                      "status=\(f.status.pillLabel) conf=\(f.confidence.label) samples=\(f.sampleCount)")
                print("   summary: \(f.humanSummary)")
                if window == .sevenDay || window == .weekly, let latest = series.last {
                    let p = PaceCalculator.pace(snapshot: latest, now: now)
                    print("   pace: \(p.verdict.rawValue) (ideal \(NumberFormatting.percent(p.idealUsageNow)), delta \(NumberFormatting.signedPoints(p.paceDelta)))")
                }
                if window == .fiveHour, let latest = series.last {
                    let scenarios = ScenarioEngine.scenarios(forecast: f, snapshot: latest)
                    for s in scenarios { print("   scenario: \(s.description)") }
                }
            }
        }


        print("")
        exit(0)
    }

    /// `ReserveGauge --oauthtest` exercises the Claude OAuth usage fetch once
    /// and prints the outcome (no token is ever printed), then exits.
    static func oauthTest() {
        print("credential in Keychain: \(ClaudeOAuthUsage.credentialExists)")
        var done = false
        ClaudeOAuthUsage.fetch { snaps in
            print("status: \(ClaudeOAuthUsage.lastStatus?.label ?? "—")")
            for s in snaps {
                let reset = s.resetAt.map { ISO8601DateFormatter().string(from: $0) } ?? "—"
                print("  \(s.windowKind.rawValue): used=\(NumberFormatting.percent(s.usedPercent)) reset=\(reset)")
            }
            done = true
        }
        // Completion arrives on the main run loop — spin it rather than block.
        let deadline = Date().addingTimeInterval(20)
        while !done && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        exit(0)
    }

    /// `ReserveGauge --copilotprobe` exercises the live Copilot quota path once
    /// (read local token → fetch → parse) and prints the outcome. The token is
    /// never printed. Lets the end-to-end path be verified on any machine that
    /// has the Copilot CLI/editor credential, then exits.
    static func copilotProbe() {
        guard let token = CopilotQuota.token() else {
            print("no token found — need either the Copilot CLI credential")
            print("(~/.config/github-copilot/{apps,hosts}.json) or `gh auth login`")
            exit(0)
        }
        print("token found (len \(token.count)) — never printed")
        switch CopilotQuota.fetch(token: token) {
        case .success(.gauge(let s)):
            let reset = s.resetAt.map { ISO8601DateFormatter().string(from: $0) } ?? "—"
            print("premium requests: used=\(NumberFormatting.percent(s.usedPercent)) window=\(s.windowKind.rawValue) reset=\(reset) plan=\(s.planType ?? "—")")
        case .success(.noGauge(let reason)):
            print("no gauge: \(reason)")
        case .failure(let e):
            print("fetch failed: \(e.message)")
        }
        exit(0)
    }

    /// `ReserveGauge --logictest` runs fast assertions over the forecast logic
    /// that has historically regressed (run-out time, status thresholds,
    /// scenario savings, confidence, negative-meter formatting). Exits non-zero
    /// on any failure so it can gate a release.
    static func logicTest() {
        var failures = 0
        func check(_ name: String, _ pass: Bool) {
            print("\(pass ? "PASS" : "FAIL") · \(name)")
            if !pass { failures += 1 }
        }

        let now = Date()
        let reset = now.addingTimeInterval(10 * 3600)

        // Run-out interpolation: 50→150% over 10h crosses 100% at the half-way mark.
        if let out = ForecastEngine.runOut(anchor: now, used: 50, projected: 150, resetAt: reset) {
            let hrs = out.timeIntervalSince(now) / 3600
            check("runOut crosses at ~5h (got \(String(format: "%.2f", hrs)))", abs(hrs - 5) < 0.05)
        } else {
            check("runOut returns a date when projected>100", false)
        }
        check("runOut nil when projection stays under 100",
              ForecastEngine.runOut(anchor: now, used: 50, projected: 80, resetAt: reset) == nil)

        // Weekly status thresholds vs the displayed projection.
        check("weeklyStatus(101) == risky", ForecastEngine.weeklyStatus(projectedUsed: 101, currentUsed: 50) == .risky)
        check("weeklyStatus(96) == watch", ForecastEngine.weeklyStatus(projectedUsed: 96, currentUsed: 50) == .watch)
        check("weeklyStatus(80) == safe", ForecastEngine.weeklyStatus(projectedUsed: 80, currentUsed: 50) == .safe)
        check("weeklyStatus(currentUsed>=100) == limited", ForecastEngine.weeklyStatus(projectedUsed: 50, currentUsed: 100) == .limited)
        check("fresh install defers optional activity hooks", !AppSettings.default.activityOrbEnabled)
        // Quota history must begin at the exact reset minute. Including earlier
        // activity from the same day severely under-forecasts a fresh window.
        let minuteBuckets = ["119": 900, "120": 100, "121": 200, "invalid": 500]
        check("token history excludes same-day activity before reset",
              UsageHistory.tokenTotal(minuteBuckets, sinceMinute: 120) == 300)

        // Every provider's snapshot forecast uses the same direction and status
        // rules. Provider-specific historical calibration may refine it, but must
        // never invert or suppress an observed positive burn.
        let providerForecasts = Provider.allCases.map { provider -> ForecastResult in
            let window: WindowKind = (provider == .grok || provider == .copilot) ? .monthly : .sevenDay
            let duration = window == .monthly ? 43_200.0 : 10_080.0
            let samples = [
                UsageSnapshot(provider: provider, timestamp: now.addingTimeInterval(-3600),
                              windowKind: window, usedPercent: 10, resetAt: reset,
                              windowDurationMins: duration, source: "logic-test"),
                UsageSnapshot(provider: provider, timestamp: now,
                              windowKind: window, usedPercent: 20, resetAt: reset,
                              windowDurationMins: duration, source: "logic-test")
            ]
            return ForecastEngine.forecast(provider: provider, window: window,
                                           snapshots: samples, basis: .last1h, now: now)
        }
        check("positive burn projects upward for every provider",
              providerForecasts.allSatisfy { ($0.projectedUsedAtReset ?? 0) > $0.currentUsedPercent })
        check("cap-crossing burn is risky for every provider",
              providerForecasts.allSatisfy { $0.status == .risky })

        // A selected forecast can cross even when the usual pattern would not.
        // Alerts must use the exact same crossing as the card/chart, not headroom or TTL.
        for var forecast in providerForecasts {
            let out = now.addingTimeInterval(2 * 3600)
            forecast.runOutAt = out
            forecast.resetAt = out.addingTimeInterval(2 * 86_400)
            forecast.usesRecentDailyPace = true
            forecast.usualProjectedUsedAtReset = 85
            check("\(forecast.provider.rawValue) alert uses selected crossing despite safe baseline",
                  NotificationManager.runOutWarning(forecast, now: now, fiveHourLead: 1800) ==
                  "Estimated run-out: \(TimeFormatting.clockWithDay(out, now: now)), 2d before reset.")
            forecast.status = .limited
            check("\(forecast.provider.rawValue) provider-confirmed limit is not a future alert",
                  NotificationManager.runOutWarning(forecast, now: now, fiveHourLead: 1800) == nil)
        }

        // Recent quota coverage, weighting and exclusion contracts live in Tools/core-regression-tests.swift.

        // Confidence can actually reach High on a data-rich window.
        check("confidence(30 samples) == high", ForecastEngine.confidence(sampleCount: 30, hasModelHistory: false) == .high)
        check("confidence(5 samples) == medium", ForecastEngine.confidence(sampleCount: 5, hasModelHistory: false) == .medium)
        check("confidence(3 samples) == low", ForecastEngine.confidence(sampleCount: 3, hasModelHistory: false) == .low)

        // Negative-remaining formatting (overshoot must read e.g. "-1%").
        check("percent(-1) == -1%", NumberFormatting.percent(-1) == "-1%")
        check("clampPercent caps at 140", NumberFormatting.clampPercent(500) == 140)

        // The historic benchmark must never peek past a checkpoint or treat an
        // active quota window as completed evidence.
        let testReset = now.addingTimeInterval(-3600)
        let historical = [
            UsageSnapshot(provider: .codex, timestamp: testReset.addingTimeInterval(-5 * 86_400), windowKind: .sevenDay, usedPercent: 0, resetAt: testReset, windowDurationMins: 10080, source: "logic-test"),
            UsageSnapshot(provider: .codex, timestamp: testReset.addingTimeInterval(-4 * 86_400), windowKind: .sevenDay, usedPercent: 12, resetAt: testReset, windowDurationMins: 10080, source: "logic-test"),
            UsageSnapshot(provider: .codex, timestamp: testReset.addingTimeInterval(-3 * 86_400), windowKind: .sevenDay, usedPercent: 24, resetAt: testReset, windowDurationMins: 10080, source: "logic-test"),
            UsageSnapshot(provider: .codex, timestamp: testReset.addingTimeInterval(-24 * 3600), windowKind: .sevenDay, usedPercent: 48, resetAt: testReset, windowDurationMins: 10080, source: "logic-test"),
            UsageSnapshot(provider: .codex, timestamp: testReset.addingTimeInterval(-6 * 3600), windowKind: .sevenDay, usedPercent: 57, resetAt: testReset, windowDurationMins: 10080, source: "logic-test"),
            UsageSnapshot(provider: .codex, timestamp: now, windowKind: .sevenDay, usedPercent: 5, resetAt: now.addingTimeInterval(7 * 86_400), windowDurationMins: 10080, source: "logic-test")
        ]
        let backtest = ForecastBacktest.evaluate(snapshots: historical, now: now)
        check("backtest excludes active window", backtest.completedWindows == 1)
        check("backtest scores retained completed checkpoints", backtest.scores.contains { $0.checkpoints > 0 })

        // Scenario savings must NOT be flattened by the 140% display clamp.
        if let snap = DemoProvider.history(for: .codex, now: now)
            .filter({ $0.windowKind == .fiveHour }).last {
            var f = ForecastEngine.forecast(provider: .codex, window: .fiveHour, snapshots: [snap], basis: .smart, now: now)
            f.status = .limitLikely
            f.currentUsedPercent = 80
            f.projectedCurve = [.init(date: now, usedPercent: 80), .init(date: now.addingTimeInterval(14400), usedPercent: 240)]
            var standard = snap
            standard.speedMode = nil
            let scenarios = ScenarioEngine.scenarios(forecast: f, snapshot: standard)
            check("faster usage exhausts sooner than the 30-minute baseline",
                  scenarios.first { $0.title == "Fast Mode on" }?.runOutAt.map { $0 > now && $0 < now.addingTimeInterval(1800) } == true)
            let maxSaving = scenarios.compactMap { $0.estimatedSavingPercent }.map(abs).max() ?? 0
            check("scenario saving survives clamp (\(String(format: "%.0f", maxSaving))pp)", maxSaving > 20)
        } else {
            check("scenario fixture available", false)
        }

        // Reset detection: a sharp drop or a later reset window counts as a reset.
        let anchor = ClaudeEstimator.WindowAnchor(
            usedPercent: 77, pctPerToken: 1e-8, resetAt: reset,
            windowDurationMins: 10080, capturedAt: now.addingTimeInterval(-3600))
        func claudeSnap(_ used: Double, reset r: Date, at t: Date) -> UsageSnapshot {
            UsageSnapshot(provider: .claude, timestamp: t, windowKind: .sevenDay,
                          usedPercent: used, resetAt: r, windowDurationMins: 10080,
                          limitName: "sevenDay", source: "claude.statusline", sourceConfidence: .high)
        }
        check("isReset true on sharp drop (77%->6%)",
              ClaudeEstimator.isReset(prior: anchor, live: claudeSnap(6, reset: reset, at: now)))
        check("isReset false on small change (77%->75%)",
              !ClaudeEstimator.isReset(prior: anchor, live: claudeSnap(75, reset: reset, at: now)))
        check("isReset true on reset-time jump",
              ClaudeEstimator.isReset(prior: anchor,
                  live: claudeSnap(78, reset: reset.addingTimeInterval(7 * 86_400), at: now)))

        let reading = claudeSnap(60, reset: reset, at: now)
        func warningHealth(_ state: ProviderHealth.State) -> ProviderHealth {
            ProviderHealth(state: state, detail: "", lastUpdate: now, lastError: nil)
        }
        check("cached quota cannot warn while a provider is unavailable, waiting or failing",
              [ProviderHealth.State.unavailable, .idle, .error].allSatisfy {
                  !NotificationManager.eligibleForWarnings(reading, health: warningHealth($0), now: now)
              })
        var estimate = reading
        estimate.sourceConfidence = .low
        check("fresh estimated quota and stale provider quota cannot trigger alerts",
              !NotificationManager.eligibleForWarnings(estimate, health: warningHealth(.connected), now: now)
              && !NotificationManager.eligibleForWarnings(reading, health: warningHealth(.connected), now: now.addingTimeInterval(3601)))
        check("fresh quota resumes alerts after the provider reconnects",
              NotificationManager.eligibleForWarnings(reading, health: warningHealth(.connected), now: now))

        let fiveHourAnchor = ClaudeEstimator.WindowAnchor(
            usedPercent: 100, pctPerToken: 1e-8, resetAt: now.addingTimeInterval(41 * 60),
            windowDurationMins: 300, capturedAt: now.addingTimeInterval(-4 * 3600))
        check("five-hour estimate preserves known reset",
              ClaudeEstimator.estimatedFiveHourResetAt(anchor: fiveHourAnchor, now: now) == fiveHourAnchor.resetAt)
        let expiredAnchor = ClaudeEstimator.WindowAnchor(
            usedPercent: 100, pctPerToken: 1e-8, resetAt: now.addingTimeInterval(-60),
            windowDurationMins: 300, capturedAt: now.addingTimeInterval(-6 * 3600))
        check("five-hour estimate does not invent a reset",
              ClaudeEstimator.estimatedFiveHourResetAt(anchor: expiredAnchor, now: now) == nil)
        check("five-hour estimate starts at a completed reset",
              ClaudeEstimator.estimatedFiveHourWindowStart(anchor: expiredAnchor, now: now) == expiredAnchor.resetAt)
        let oldAnchor = ClaudeEstimator.WindowAnchor(
            usedPercent: 100, pctPerToken: 1e-8, resetAt: now.addingTimeInterval(-6 * 3600),
            windowDurationMins: 300, capturedAt: now.addingTimeInterval(-10 * 3600))
        check("five-hour estimate keeps a five-hour ceiling",
              ClaudeEstimator.estimatedFiveHourWindowStart(anchor: oldAnchor, now: now)
                == now.addingTimeInterval(-5 * 3600))
        check("future reset schedules at its deadline",
              ResetReminderScheduler.delay(
                resetAt: now.addingTimeInterval(41 * 60), now: now) == 41 * 60)
        check("past reset is not scheduled",
              ResetReminderScheduler.delay(resetAt: now.addingTimeInterval(-1), now: now) == nil)

        let rememberedFuture = RememberedWindow(windowKind: .fiveHour, usedPercent: 100,
                                                resetAt: now.addingTimeInterval(41 * 60))
        let rememberedPast = RememberedWindow(windowKind: .sevenDay, usedPercent: 100,
                                              resetAt: now.addingTimeInterval(-1))
        check("remembered future reset is explicitly expected",
              rememberedFuture.resetState(now: now) == .expected(now.addingTimeInterval(41 * 60)))
        check("remembered elapsed reset requires confirmation",
              rememberedPast.resetState(now: now) == .elapsed(now.addingTimeInterval(-1)))
        check("inactive reset identifiers are stable per account and window",
              NotificationManager.inactiveResetIdentifier(provider: .claude, accountKey: "a", window: .fiveHour)
                == NotificationManager.inactiveResetIdentifier(provider: .claude, accountKey: "a", window: .fiveHour))
        check("inactive reset identifiers do not collide between windows",
              NotificationManager.inactiveResetIdentifier(provider: .claude, accountKey: "a", window: .fiveHour)
                != NotificationManager.inactiveResetIdentifier(provider: .claude, accountKey: "a", window: .sevenDay))

        let registryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("reservegauge-account-registry-selftest-\(UUID().uuidString)", isDirectory: true)
        let registryURL = registryDirectory.appendingPathComponent("accounts.json")
        try? FileManager.default.createDirectory(at: registryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: registryDirectory) }
        let registry = AccountRegistry(url: registryURL)
        registry.record(provider: .claude, accountKey: "remembered", label: "Claude account",
                        windows: [rememberedFuture], now: now)
        let reloadedRegistry = AccountRegistry(url: registryURL)
        check("remembered account persists across registry reload",
              reloadedRegistry.inactive(provider: .claude, activeKey: "active").first?.windows == [rememberedFuture])

        let invalidLicenceBody = Data(#"{"activated":false,"error":"License key not found."}"#.utf8)
        let invalidLicence = try? LicenseManager.lemonSqueezyResponse(
            data: invalidLicenceBody, statusCode: 404)
        check("licence API preserves structured 4xx errors",
              invalidLicence?["error"] as? String == "License key not found.")
        check("licence API treats server failures as offline",
              (try? LicenseManager.lemonSqueezyResponse(data: Data("{}".utf8), statusCode: 503)) == nil)
        check("licence API treats rate limits as offline",
              (try? LicenseManager.lemonSqueezyResponse(data: Data("{}".utf8), statusCode: 429)) == nil)

        let reserveGaugeMeta: [String: Any] = ["meta": [
            "store_id": 403_607, "product_id": 1_162_908, "variant_id": 1_819_552
        ]]
        check("licence metadata accepts ReserveGauge product",
              LicenseManager.isReserveGaugeLicence(reserveGaugeMeta))
        var wrongVariant = reserveGaugeMeta
        wrongVariant["meta"] = [
            "store_id": 403_607, "product_id": 1_162_908, "variant_id": 1
        ]
        check("licence metadata rejects another variant",
              !LicenseManager.isReserveGaugeLicence(wrongVariant))
        check("licence metadata rejects a missing identity",
              !LicenseManager.isReserveGaugeLicence([:]))

        // A customer must never be shown Lemon Squeezy's raw developer strings.
        check("unknown licence key gets an actionable message",
              LicenseManager.friendlyError("license_key not found.").contains("couldn’t find"))
        check("revoked licence key explains what to do",
              LicenseManager.friendlyError("license_key has been disabled.").contains("no longer active"))
        check("licence errors never leak the raw API string",
              !LicenseManager.friendlyError("license_key not found.").contains("license_key"))
        check("missing licence error still says something useful",
              LicenseManager.friendlyError(nil).contains("purchase email"))

        // Forecast track record: no samples means no claim, and one freak window
        // must not drag the median.
        typealias Acc = ForecastCalibration.Sample
        let accSample = { (predicted: Double, actual: Double) in
            Acc(at: now, predicted: predicted, actual: actual)
        }
        check("no graded windows makes no accuracy claim",
              ForecastCalibration.medianAbsError([]) == nil)
        check("single window reports its own error",
              ForecastCalibration.medianAbsError([accSample(80, 83)]) == 3)
        check("accuracy uses absolute error in both directions",
              ForecastCalibration.medianAbsError([accSample(80, 77)]) == 3)
        check("median ignores one freak window",
              ForecastCalibration.medianAbsError([
                  accSample(80, 82), accSample(70, 71), accSample(60, 95)]) == 2)
        check("even sample count averages the middle pair",
              ForecastCalibration.medianAbsError([
                  accSample(80, 82), accSample(70, 74)]) == 3)
        check("legacy factor without evidence is ignored",
              ForecastCalibration.validatedFactor(rawFactor: 0.7, sampleCount: 6,
                                                  samples: [accSample(80, 70), accSample(70, 60)],
                                                  evidenceStartedAt: nil) == 1)
        check("poor calibration accuracy is ignored",
              ForecastCalibration.validatedFactor(rawFactor: 0.7, sampleCount: 3,
                                                  samples: [accSample(59, 98), accSample(92, 63), accSample(140, 53)],
                                                  evidenceStartedAt: now) == 1)
        check("two accurate outcomes permit calibration",
              ForecastCalibration.validatedFactor(rawFactor: 0.8, sampleCount: 2,
                                                  samples: [accSample(80, 85), accSample(70, 74)],
                                                  evidenceStartedAt: now) == 0.8)

        // Burn series must split on a reset so it never blends across windows.
        let split = BurnRateCalculator.latestSeries([
            claudeSnap(70, reset: reset, at: now.addingTimeInterval(-7200)),
            claudeSnap(75, reset: reset, at: now.addingTimeInterval(-3600)),
            claudeSnap(5, reset: reset.addingTimeInterval(7 * 86_400), at: now),
        ])
        check("latestSeries drops pre-reset samples (\(split.count) kept)",
              split.count == 1 && split.first?.usedPercent == 5)

        // Model-id prettifier (drives the provider card's model chip).
        check("displayName fable", ClaudeEstimator.displayName(forModelId: "claude-fable-5") == "Fable 5")
        check("displayName fable 1m", ClaudeEstimator.displayName(forModelId: "claude-fable-5[1m]") == "Fable 5 (1M context)")
        check("displayName opus", ClaudeEstimator.displayName(forModelId: "claude-opus-4-8") == "Opus 4.8")
        check("displayName drops date stamp", ClaudeEstimator.displayName(forModelId: "claude-haiku-4-5-20251001") == "Haiku 4.5")

        // Transcript settings replace stale bridge metadata as one coherent context.
        let staleMeta = ClaudeEstimator.CurrentSettings(
            modelId: "claude-opus-4-8", modelDisplayName: "Opus 4.8 (1M context)",
            effortLevel: "low", thinkingEnabled: true, capturedAt: now.addingTimeInterval(-86_400))
        let merged = ClaudeEstimator.mergingCurrentSettings(staleMeta, transcript: ("claude-fable-5", now, "medium", false), now: now)
        check("merge prefers fresher transcript model",
              merged?.modelId == "claude-fable-5" && merged?.modelDisplayName == "Fable 5")
        check("merge reads actual transcript effort", merged?.effortLevel == "medium")
        let freshMeta = ClaudeEstimator.CurrentSettings(
            modelId: "claude-opus-4-8", modelDisplayName: "Opus 4.8",
            effortLevel: "high", thinkingEnabled: nil, capturedAt: now)
        check("merge keeps fresher meta model",
              ClaudeEstimator.mergingCurrentSettings(freshMeta, transcript: ("claude-fable-5", now.addingTimeInterval(-3600), "low", false), now: now)?.modelId == "claude-opus-4-8")

        // Identity comes from the authenticated profile, never a Keychain item name.
        let profileA = Data(#"{"account":{"uuid":"11111111-1111-4111-8111-111111111111"},"organization":{"uuid":"33333333-3333-4333-8333-333333333333"}}"#.utf8)
        let profileB = Data(#"{"account":{"uuid":"22222222-2222-4222-8222-222222222222"},"organization":{"uuid":"33333333-3333-4333-8333-333333333333"}}"#.utf8)
        let accountA = ClaudeAccountIdentity.key(profileData: profileA)
        let accountB = ClaudeAccountIdentity.key(profileData: profileB)
        check("Claude account key is deterministic", accountA != nil && accountA == ClaudeAccountIdentity.key(profileData: profileA))
        check("Claude same-tier accounts stay distinct", accountA != accountB)
        check("Claude unknown profile has no invented identity", ClaudeAccountIdentity.key(profileData: Data("{}".utf8)) == nil)

        // Grok billing: the documented sample body derives ~2.3% on a monthly window.
        if let grok = GrokBilling.snapshot(from: Data("""
        {"config":{"monthlyLimit":{"val":4000},"used":{"val":92},"billingPeriodStart":"2026-06-01T00:00:00+00:00","billingPeriodEnd":"2026-07-01T00:00:00+00:00"}}
        """.utf8)) {
            check("grok usedPercent ~2.3 (got \(String(format: "%.2f", grok.usedPercent)))", abs(grok.usedPercent - 2.3) < 0.01)
            check("grok windowKind == monthly", grok.windowKind == .monthly)
        } else {
            check("grok billing parses sample body", false)
        }
        // Grok with no included credits (monthlyLimit 0, live shape Sep 2026) is
        // "limit reached", not an unparseable body that hides the provider.
        if let grokZero = GrokBilling.snapshot(from: Data("""
        {"config":{"monthlyLimit":{"val":0},"used":{"val":10},"onDemandCap":{"val":0},"billingPeriodStart":"2026-09-01T00:00:00+00:00","billingPeriodEnd":"2026-10-01T00:00:00+00:00"}}
        """.utf8)) {
            check("grok zero limit → 100% used (got \(String(format: "%.0f", grokZero.usedPercent)))", grokZero.usedPercent == 100)
        } else {
            check("grok zero-limit body still parses", false)
        }

        // Copilot: real copilot_internal/user shape → 11.496% used, monthly.
        let copilotBody = Data("""
        {"copilot_plan":"individual","quota_reset_date":"2026-08-01","quota_snapshots":{"premium_interactions":{"entitlement":1500,"percent_remaining":88.504,"unlimited":false,"quota_id":"premium_interactions"}}}
        """.utf8)
        if case .gauge(let cop)? = CopilotQuota.snapshot(from: copilotBody) {
            check("copilot usedPercent ~11.50 (got \(String(format: "%.2f", cop.usedPercent)))", abs(cop.usedPercent - 11.496) < 0.01)
            check("copilot windowKind == monthly", cop.windowKind == .monthly)
            check("copilot planType Individual", cop.planType == "Individual")
        } else {
            check("copilot user parses sample body", false)
        }
        // Unlimited plans yield no gauge, not a parse error.
        let unlimitedBody = Data("""
        {"quota_snapshots":{"premium_interactions":{"unlimited":true,"percent_remaining":100.0}}}
        """.utf8)
        if case .noGauge? = CopilotQuota.snapshot(from: unlimitedBody) {
            check("copilot unlimited → no gauge", true)
        } else {
            check("copilot unlimited → no gauge", false)
        }
        // Token-based billing (has_quota=false, entitlement=0): percent_remaining
        // is 0 but that must NOT read as 100% used — it's "no gauge".
        let noQuotaBody = Data("""
        {"copilot_plan":"individual","quota_snapshots":{"premium_interactions":{"unlimited":false,"has_quota":false,"entitlement":0,"percent_remaining":0.0}}}
        """.utf8)
        if case .noGauge? = CopilotQuota.snapshot(from: noQuotaBody) {
            check("copilot no-quota → no gauge (not 100% used)", true)
        } else {
            check("copilot no-quota → no gauge (not 100% used)", false)
        }

        print(failures == 0 ? "\nAll logic tests passed." : "\n\(failures) logic test(s) FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    /// `ReserveGauge --usagetest` aggregates local token logs and prints the
    /// last 7 days per provider, then exits.
    static func usageTest() {
        let history = UsageHistory()
        history.refreshSync()
        for provider in Provider.allCases {
            print("\n=== \(provider.displayName) daily tokens ===")
            for (day, tok) in history.recentSeries(provider, days: 7) {
                print("  \(day): \(NumberFormatting.tokens(tok))  (\(tok))")
            }
            print("  avg/day: \(NumberFormatting.tokens(Int(history.averageDailyTokens(provider))))")
            let usd = history.costUSD(provider, since: Date().addingTimeInterval(-7 * 86_400))
            print("  est spend 7d: $\(String(format: "%.2f", usd)) (~£\(String(format: "%.2f", usd * 0.79)))")
        }
        if let w = history.peakWindow() {
            print("\nPeak window (local): \(String(format: "%02d:00-%02d:00", w.start, w.end % 24))")
        }
        print("")
        exit(0)
    }

    /// `ReserveGauge --forecastdebug` runs the real calibrated projection on the
    /// live long-window snapshot and prints every intermediate term, then exits.
    static func forecastDebug() {
        let store = SnapshotStore()
        let all = store.all()
        let history = UsageHistory()
        history.refreshSync()
        let now = Date()
        CalibratedForecast.debug = true
        print("now = \(ISO8601DateFormatter().string(from: now))")
        for provider in Provider.allCases {
            let longSnaps = all.filter {
                $0.provider == provider && ($0.windowKind == .sevenDay || $0.windowKind == .weekly)
            }
            guard let latest = longSnaps.sorted(by: { $0.timestamp < $1.timestamp }).last else {
                print("\n=== \(provider.displayName): no long-window snapshot ===")
                continue
            }
            let calKey = "\(provider.rawValue)-long"
            let factor = ForecastCalibration.factor(calKey)
            print("\n=== \(provider.displayName) [\(latest.windowKind.rawValue)]  calib factor=\(factor) ===")

            // Daily history + weekday profile, to sanity-check the weekday weighting.
            let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"; df.timeZone = .current
            let wdName = ["", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            print("  daily tokens (last 16d):")
            for (day, tok) in history.recentSeries(provider, days: 16, now: now) {
                let wd = df.date(from: day).map { Calendar.current.component(.weekday, from: $0) } ?? 0
                print("    \(day) \(wd < wdName.count ? wdName[wd] : "?")  \(NumberFormatting.tokens(tok))  (\(tok))")
            }
            let wf = history.weekdayFactors(provider, now: now)
            let wfStr = (1...7).map { "\(wdName[$0])=\(String(format: "%.2f", wf[$0] ?? 1))" }.joined(separator: " ")
            print("  weekdayFactors: \(wfStr)")
            if let pk = history.peakWindow() {
                print("  peak hours (local): \(String(format: "%02d:00-%02d:00", pk.start, pk.end % 24))")
            }
            _ = CalibratedForecast.project(provider: provider, longSnapshot: latest,
                                           history: history,
                                           quotaSnapshots: longSnaps.filter { $0.windowKind == latest.windowKind },
                                           effortScale: 1.0,
                                           calibrationFactor: factor, now: now)
        }
        print("")
        exit(0)
    }

    /// `ReserveGauge --forecastbacktest` scores the raw bases and the dashboard Smart selector
    /// using the quota evidence available at the time of each checkpoint.
    static func forecastBacktest() {
        let store = SnapshotStore()
        let snapshots = store.all()
        let report = ForecastBacktest.evaluate(snapshots: snapshots)
        let iso = ISO8601DateFormatter()
        print("Snapshot backtest (all retained local snapshots)")
        print("  retained: \(report.retainedSnapshots) rows from \(report.earliestSnapshot.map(iso.string(from:)) ?? "—") to \(report.latestSnapshot.map(iso.string(from:)) ?? "—")")
        print("  completed windows: \(report.completedWindows)")
        if report.scores.isEmpty {
            print("  insufficient evidence: no completed window had a valid forecast checkpoint")
        } else {
            for score in report.scores.sorted(by: {
                if $0.provider != $1.provider { return $0.provider.rawValue < $1.provider.rawValue }
                if $0.windowKind != $1.windowKind { return $0.windowKind.rawValue < $1.windowKind.rawValue }
                return $0.meanAbsoluteErrorPP < $1.meanAbsoluteErrorPP
            }) {
                print("  \(score.provider.displayName) \(score.windowKind.displayName) \(score.basis.shortLabel): n=\(score.checkpoints), windows=\(score.windows), MAE=\(String(format: "%.1f", score.meanAbsoluteErrorPP))pp, median=\(String(format: "%.1f", score.medianAbsoluteErrorPP))pp, bias=\(String(format: "%+.1f", score.signedBiasPP))pp")
            }
            let eligible = report.scores.filter { $0.checkpoints >= 24 && $0.windows >= 3 }
            if eligible.isEmpty {
                print("  decision: insufficient evidence to select a new default (need 24 checkpoints across 3 windows)")
            } else {
                print("  decision: compare eligible methods within each provider and window with settled live ledger forecasts before changing defaults")
            }
        }
        let ledger = ForecastLedger.all()
        let completed = ledger.filter(\.isComplete)
        let unscorable = ledger.filter { $0.isSettled && !$0.isComplete }
        print("Forecast ledger: \(ledger.count) checkpoint(s), \(completed.count) completed, \(unscorable.count) unscorable after a monitoring gap")
        let bySeries = Dictionary(grouping: completed) {
            "\($0.provider.displayName) \($0.windowKind.displayName) \($0.basis.shortLabel)"
        }
        for group in bySeries.keys.sorted() {
            let rows = bySeries[group] ?? []
            let errors = rows.compactMap(\.errorPP)
            guard !errors.isEmpty else { continue }
            let mae = errors.map(abs).reduce(0, +) / Double(errors.count)
            print("  live \(group): n=\(errors.count), windows=\(Set(rows.map(\.resetAt)).count), MAE=\(String(format: "%.1f", mae))pp")
        }
        print("Smart replay uses quota readings known at each checkpoint. The live ledger also captures the token-history fallback and effort settings in effect at the time.")
        exit(0)
    }

    /// `ReserveGauge --dumpstore` decodes the live NDJSON store via the real
    /// code paths and prints each snapshot. Verifies bridge/provider output is
    /// readable (date formats especially), then exits.
    static func dumpStore() {
        let store = SnapshotStore()
        let all = store.all()
        print("Store: \(all.count) snapshot(s) at \(LocalFileStore.snapshotsURL.path)")
        for s in all.sorted(by: { $0.timestamp < $1.timestamp }) {
            let reset = s.resetAt.map { ISO8601DateFormatter().string(from: $0) } ?? "—"
            print("  \(s.provider.rawValue)/\(s.windowKind.rawValue) used=\(NumberFormatting.percent(s.usedPercent)) " +
                  "reset=\(reset) model=\(s.modelDisplayName ?? "—") effort=\(s.effortLevel ?? "—") src=\(s.source) ts=\(ISO8601DateFormatter().string(from: s.timestamp))")
        }
        exit(0)
    }
}

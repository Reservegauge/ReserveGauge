import Foundation

/// Aggregates real daily token usage from local provider logs (counts only, no
/// content): Codex session rollouts and Claude Code transcripts. Used to learn
/// the user's actual daily usage pattern and calibrate forecasts.
///
/// Privacy: aggregates retain token counts, timestamps, model names and message
/// IDs for deduplication, never message content. The cache stays on this Mac.
final class UsageHistory: @unchecked Sendable {

    // recompute() rebuilds these wholesale on the background `queue`, while the
    // forecast reads them from computeQueue. Swift dictionaries are not safe for
    // concurrent read/reassign, so the published values live behind `stateLock`:
    // readers get a consistent COW copy, the rebuild swaps under the lock.
    private let stateLock = NSLock()
    private var _dailyTokens: [Provider: [String: Int]] = [.codex: [:], .claude: [:]]
    private var _hourlyTokens: [Provider: [Int: Int]] = [.codex: [:], .claude: [:]]
    private var _minuteTokens: [Provider: [String: Int]] = [:]
    private var _minuteCostUSD: [Provider: [String: Double]] = [:]
    private var _dailyCostUSD: [Provider: [String: Double]] = [.codex: [:], .claude: [:]]

    /// Per-day token totals per provider, keyed by "yyyy-MM-dd".
    var dailyTokens: [Provider: [String: Int]] { stateLock.lock(); defer { stateLock.unlock() }; return _dailyTokens }
    /// Per-hour-of-day (local) token totals per provider, hour 0...23.
    var hourlyTokens: [Provider: [Int: Int]] { stateLock.lock(); defer { stateLock.unlock() }; return _hourlyTokens }
    /// Per-day estimated spend (USD) per provider, keyed by "yyyy-MM-dd".
    var dailyCostUSD: [Provider: [String: Double]] { stateLock.lock(); defer { stateLock.unlock() }; return _dailyCostUSD }

    private struct FileAgg: Codable {
        var size: Int
        var mtime: Double
        var fileNumber: UInt64?
        // Older entries may have marked an unreadable file as consumed.
        var verifiedRead: Bool?
        var provider: String
        var byDay: [String: Int]
        var byHour: [String: Int]?
        var byDayCost: [String: Double]?
        /// Tokens bucketed by epoch-minute (key = String(epochMinute)), for the
        /// rolling-window sums. Optional so old caches decode (nil → rebuilt).
        var byMinute: [String: Int]?
        /// Byte offset already parsed; lets a grown (append-only) file be scanned
        /// incrementally instead of re-read whole.
        var parsedBytes: Int?
        var claudeUsage: [String: ClaudeUsage]?
        var costByMinute: [String: Double]?
    }

    private struct ClaudeUsage: Codable {
        var date: Date
        var input: Int
        var output: Int
        var cacheRead: Int
        var cacheWrite: Int
        var model: String?
        var tokens: Int { input + output + cacheRead + cacheWrite }
        var cost: Double { Pricing.cost(Pricing.claudeRate(model: model), input: input,
                                       output: output, cacheRead: cacheRead, cacheWrite: cacheWrite) }
    }
    private typealias Aggregate = (day: [String: Int], hour: [String: Int], cost: [String: Double],
                                  minute: [String: Int], minuteCost: [String: Double], seen: [String: ClaudeUsage])

    private let homeDirectory: URL
    private let timeZone: () -> TimeZone
    private var cachedTimeZone: String
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = timeZone()
        return value
    }

    private var cache: [String: FileAgg] = [:]
    private var cacheNeedsSave = false
    private let cacheURL: URL
    private let openTranscript: (URL) throws -> FileHandle
    // .utility so the background scan runs on efficiency cores (battery), while
    // sync reads from the main thread still inherit the caller's priority.
    private let queue: DispatchQueue
    private let lookbackDays = 31          // bound the scan to recent files

    init(cacheDirectory: URL = LocalFileStore.baseDirectory,
         homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory()),
         timeZone: @escaping () -> TimeZone = { .current },
         queue: DispatchQueue = DispatchQueue(label: "reservegauge.usagehistory", qos: .utility),
         openTranscript: @escaping (URL) throws -> FileHandle = { try FileHandle(forReadingFrom: $0) }) {
        self.queue = queue
        self.openTranscript = openTranscript
        self.cacheURL = cacheDirectory.appendingPathComponent("usage-history-cache.json")
        self.homeDirectory = homeDirectory
        self.timeZone = timeZone
        self.cachedTimeZone = timeZone().identifier
        loadCache()
        recompute()
    }

    // MARK: - Public queries

    func tokens(_ provider: Provider, since: Date) -> Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return Self.tokenTotal(_minuteTokens[provider] ?? [:], sinceMinute: Int(since.timeIntervalSince1970 / 60))
    }

    /// Sum token buckets from an exact instant. Quota windows rarely start at
    /// midnight, so a day-level cutoff can include hours of pre-reset activity
    /// and make each quota percentage point look much more expensive than it is.
    nonisolated static func tokenTotal(_ byMinute: [String: Int], sinceMinute: Int) -> Int {
        byMinute.reduce(0) { total, entry in
            guard let minute = Int(entry.key), minute >= sinceMinute else { return total }
            return total + entry.value
        }
    }

    func tokensToday(_ provider: Provider, now: Date = Date()) -> Int {
        (dailyTokens[provider] ?? [:])[dayKey(now)] ?? 0
    }

    /// Fired (on main) after a background scan refreshes the cache, so the UI can
    /// recompute and pick up new values.
    var onCacheUpdated: (() -> Void)?

    /// Rolling token sum from Claude transcripts with timestamp >= `since`, counts
    /// only. Served entirely from the in-memory minute buckets the incremental
    /// scan maintains — no file reads, no background scan. (Transcripts are parsed
    /// once, incrementally, by `scan()`; this just sums the cached buckets.)
    func rollingClaudeTokens(since: Date) -> Int { tokens(.claude, since: since) }

    /// Average tokens per day over the last `days` days that had any usage.
    func averageDailyTokens(_ provider: Provider, lastDays days: Int = 7, now: Date = Date()) -> Double {
        let recent = lastDayKeys(days, now: now)
        let values = recent.map { (dailyTokens[provider] ?? [:])[$0] ?? 0 }
        let active = values.filter { $0 > 0 }
        guard !active.isEmpty else { return 0 }
        return Double(active.reduce(0, +)) / Double(active.count)
    }

    /// Last `days` daily totals (oldest first) for charting.
    func recentSeries(_ provider: Provider, days: Int = 7, now: Date = Date()) -> [(day: String, tokens: Int)] {
        lastDayKeys(days, now: now).map { ($0, (dailyTokens[provider] ?? [:])[$0] ?? 0) }
    }

    /// Recency-weighted daily token volume over the last `days` active days:
    /// an EWMA that weights the most recent day heaviest, so a usage spike over
    /// the last day or two is reflected fast (unlike a flat average that lags).
    /// Tracks ramp-downs too. Returns 0 with no active days.
    func recencyWeightedDailyTokens(_ provider: Provider, lastDays days: Int = 7,
                                    decay: Double = 0.6, now: Date = Date()) -> Double {
        let active = recentSeries(provider, days: days, now: now)
            .map(\.tokens).filter { $0 > 0 }
        guard !active.isEmpty else { return 0 }
        var weight = 1.0, weightSum = 0.0, valueSum = 0.0
        for tokens in active.reversed() {   // newest first
            valueSum += Double(tokens) * weight
            weightSum += weight
            weight *= decay
        }
        return valueSum / weightSum
    }

    /// Rolling 7-day token totals in `weeks` buckets, oldest first — for the
    /// week-over-week trend (the last bucket is the current rolling week).
    func weeklyTotals(_ provider: Provider, weeks: Int = 4, now: Date = Date()) -> [Int] {
        let daily = recentSeries(provider, days: weeks * 7, now: now).map(\.tokens)
        return stride(from: 0, to: daily.count, by: 7).map { i in
            daily[i..<min(i + 7, daily.count)].reduce(0, +)
        }
    }

    // MARK: - Refresh

    /// Rescan changed/new log files on a background queue, then call back on main.
    func refresh(providers: Set<Provider> = [.codex, .claude], completion: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.scan(providers: providers)
            self.recompute()
            self.saveCache()
            DispatchQueue.main.async { completion() }
        }
    }

    /// Synchronous scan for CLI diagnostics.
    func refreshSync(providers: Set<Provider> = [.codex, .claude]) {
        queue.sync { scan(providers: providers); recompute(); saveCache() }
    }

    private func scan(providers: Set<Provider>) {
        let zone = timeZone().identifier
        if cachedTimeZone != zone {
            cache.removeAll()
            cachedTimeZone = zone
            cacheNeedsSave = true
        }
        let cutoff = Date().addingTimeInterval(-Double(lookbackDays) * 86_400)
        var live = Set<String>()

        for provider in [Provider.codex, .claude] where providers.contains(provider) {
            let files = provider == .codex ? codexFiles() : claudeFiles()
            for url in files {
                let path = url.path
                live.insert(path)
                guard var attrs = try? FileManager.default.attributesOfItem(atPath: path) else { continue }
                var transcript = url
                if attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                    transcript = url.resolvingSymlinksInPath()
                    guard let target = try? FileManager.default.attributesOfItem(atPath: transcript.path) else { continue }
                    attrs = target
                }
                guard let size = attrs[.size] as? Int,
                      let mod = attrs[.modificationDate] as? Date else { continue }
                if mod < cutoff {
                    live.remove(path)
                    continue
                }
                let modTS = mod.timeIntervalSince1970
                let fileNumber = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
                let compatible = cache[path].flatMap { cached -> FileAgg? in
                    guard cached.verifiedRead == true, cached.provider == provider.rawValue,
                          cached.fileNumber == fileNumber, cached.byMinute != nil,
                          let offset = cached.parsedBytes, offset >= 0, offset <= cached.size else { return nil }
                    return cached
                }
                if let cached = compatible, cached.size == size, cached.mtime == modTS {
                    continue   // unchanged
                }
                func aggregate(_ text: String, seen: [String: ClaudeUsage] = [:]) -> Aggregate {
                    provider == .codex ? aggregateCodex(text: text) : aggregateClaude(text: text, seen: seen)
                }
                // Append-only growth: parse ONLY the newly-appended bytes and merge
                // into the cached aggregates. This keeps an actively-growing 40MB+
                // transcript at near-zero per-scan cost (was a full re-parse each time).
                if let cached = compatible, let offset = cached.parsedBytes, size > cached.size {
                    guard let inc = newText(transcript, from: offset, to: size) else { continue }
                    let part = aggregate(inc.text, seen: cached.claudeUsage ?? [:])
                    var merged = cached
                    for (k, v) in part.day { merged.byDay[k, default: 0] += v }
                    var hr = merged.byHour ?? [:];      for (k, v) in part.hour   { hr[k, default: 0] += v };  merged.byHour = hr
                    var co = merged.byDayCost ?? [:];   for (k, v) in part.cost   { co[k, default: 0] += v };  merged.byDayCost = co
                    var mn = merged.byMinute ?? [:];    for (k, v) in part.minute { mn[k, default: 0] += v };  merged.byMinute = mn
                    var costs = merged.costByMinute ?? [:]
                    for (k, v) in part.minuteCost { costs[k, default: 0] += v }
                    merged.costByMinute = costs
                    merged.claudeUsage = part.seen
                    merged.size = size; merged.mtime = modTS; merged.parsedBytes = inc.end
                    cache[path] = merged
                    cacheNeedsSave = true
                    continue
                }
                // Cold, shrunk, or rewritten: full parse.
                guard let whole = newText(transcript, from: 0, to: size) else { continue }
                let agg = aggregate(whole.text)
                cache[path] = FileAgg(size: size, mtime: modTS, fileNumber: fileNumber, verifiedRead: true,
                                      provider: provider.rawValue, byDay: agg.day, byHour: agg.hour, byDayCost: agg.cost,
                                      byMinute: agg.minute, parsedBytes: whole.end,
                                      claudeUsage: agg.seen, costByMinute: agg.minuteCost)
                cacheNeedsSave = true
            }
        }
        // Drop cache entries for files no longer in the recent window.
        let stale = cache.keys.filter { !live.contains($0) }
        for path in stale { cache.removeValue(forKey: path) }
        if !stale.isEmpty { cacheNeedsSave = true }
    }

    private func recompute() {
        var totals: [Provider: [String: Int]] = [.codex: [:], .claude: [:]]
        var hourTotals: [Provider: [Int: Int]] = [.codex: [:], .claude: [:]]
        var costTotals: [Provider: [String: Double]] = [.codex: [:], .claude: [:]]
        var minuteTotals: [Provider: [String: Int]] = [:]
        var minuteCosts: [Provider: [String: Double]] = [:]
        var messages: [String: ClaudeUsage] = [:]
        for agg in cache.values {
            guard let provider = Provider(rawValue: agg.provider) else { continue }
            for (day, tokens) in agg.byDay {
                totals[provider, default: [:]][day, default: 0] += tokens
            }
            for (hour, tokens) in (agg.byHour ?? [:]) {
                if let h = Int(hour) { hourTotals[provider, default: [:]][h, default: 0] += tokens }
            }
            for (day, cost) in (agg.byDayCost ?? [:]) {
                costTotals[provider, default: [:]][day, default: 0] += cost
            }
            for (minute, count) in agg.byMinute ?? [:] { minuteTotals[provider, default: [:]][minute, default: 0] += count }
            for (minute, cost) in agg.costByMinute ?? [:] { minuteCosts[provider, default: [:]][minute, default: 0] += cost }
            // Resumed/forked transcripts can contain the same message in another file.
            // Remove identified messages from per-file totals, then add their union once.
            for (key, message) in agg.claudeUsage ?? [:] {
                let day = dayKey(message.date)
                let hour = calendar.component(.hour, from: message.date)
                let minute = String(Int(message.date.timeIntervalSince1970 / 60))
                totals[provider, default: [:]][day, default: 0] -= message.tokens
                hourTotals[provider, default: [:]][hour, default: 0] -= message.tokens
                costTotals[provider, default: [:]][day, default: 0] -= message.cost
                minuteTotals[provider, default: [:]][minute, default: 0] -= message.tokens
                minuteCosts[provider, default: [:]][minute, default: 0] -= message.cost
                if let old = messages[key] {
                    var combined = message
                    combined.date = min(old.date, message.date)
                    combined.input = max(old.input, message.input)
                    combined.output = max(old.output, message.output)
                    combined.cacheRead = max(old.cacheRead, message.cacheRead)
                    combined.cacheWrite = max(old.cacheWrite, message.cacheWrite)
                    combined.model = old.model ?? message.model
                    messages[key] = combined
                } else { messages[key] = message }
            }
        }
        for message in messages.values {
            let day = dayKey(message.date)
            let hour = calendar.component(.hour, from: message.date)
            let minute = String(Int(message.date.timeIntervalSince1970 / 60))
            totals[.claude, default: [:]][day, default: 0] += message.tokens
            hourTotals[.claude, default: [:]][hour, default: 0] += message.tokens
            costTotals[.claude, default: [:]][day, default: 0] += message.cost
            minuteTotals[.claude, default: [:]][minute, default: 0] += message.tokens
            minuteCosts[.claude, default: [:]][minute, default: 0] += message.cost
        }
        stateLock.lock()
        _dailyTokens = totals
        _hourlyTokens = hourTotals
        _dailyCostUSD = costTotals
        _minuteTokens = minuteTotals
        _minuteCostUSD = minuteCosts
        stateLock.unlock()
    }

    // MARK: - Cost queries (USD)

    func costUSD(_ provider: Provider, since: Date) -> Double {
        stateLock.lock(); defer { stateLock.unlock() }
        let cutoff = Int(since.timeIntervalSince1970 / 60)
        return (_minuteCostUSD[provider] ?? [:]).reduce(0) { result, item in
            result + ((Int(item.key) ?? Int.min) >= cutoff ? item.value : 0)
        }
    }

    func costTodayUSD(_ provider: Provider, now: Date = Date()) -> Double {
        (dailyCostUSD[provider] ?? [:])[dayKey(now)] ?? 0
    }

    /// Busiest contiguous local-hour block across both providers, e.g. (14, 18).
    func peakWindow(blockHours: Int = 4, providers: Set<Provider> = [.codex, .claude]) -> (start: Int, end: Int)? {
        var combined = [Int](repeating: 0, count: 24)
        for provider in [Provider.codex, .claude] where providers.contains(provider) {
            for (hour, tokens) in hourlyTokens[provider] ?? [:] where hour >= 0 && hour < 24 {
                combined[hour] += tokens
            }
        }
        guard combined.reduce(0, +) > 0 else { return nil }
        var bestStart = 0, bestSum = -1
        for start in 0...(24 - blockHours) {
            let sum = combined[start..<(start + blockHours)].reduce(0, +)
            if sum > bestSum { bestSum = sum; bestStart = start }
        }
        return (bestStart, bestStart + blockHours)
    }

    /// Fraction of a typical day's tokens per local hour (sums to ~1), or nil.
    private func normalizedHourly(_ provider: Provider) -> [Double]? {
        var arr = [Double](repeating: 0, count: 24)
        for (h, t) in hourlyTokens[provider] ?? [:] where h >= 0 && h < 24 { arr[h] = Double(t) }
        let total = arr.reduce(0, +)
        guard total > 0 else { return nil }
        return arr.map { $0 / total }
    }

    /// Per-weekday intensity relative to a typical active day (Calendar weekday
    /// 1=Sun…7=Sat → factor). >1 = heavier than usual on that weekday, <1 =
    /// quieter. Shrunk toward 1 by sample count so a thin history (one or two of
    /// each weekday) can't overfit. Empty when there's no daily history yet.
    func weekdayFactors(_ provider: Provider, now: Date) -> [Int: Double] {
        let daily = dailyTokens[provider] ?? [:]
        guard !daily.isEmpty else { return [:] }
        let cal = calendar
        let todayKey = dayKey(now)
        // Gather genuinely-worked days only. This measures intensity WHEN you
        // work, so it must exclude:
        //   • the partial current day (today counts as a "light" full day until
        //     it's over, which wrongly drags its weekday down),
        //   • zero-usage days (a day off is not the same as a light working day),
        //   • ramp/noise days far below your normal volume (e.g. the first days
        //     after install), which otherwise tank whatever weekday they land on.
        var worked: [(wd: Int, tok: Int)] = []
        for offset in 0..<lookbackDays {
            guard let d = cal.date(byAdding: .day, value: -offset, to: now) else { continue }
            let key = dayKey(d)
            if key == todayKey { continue }
            let tokens = daily[key] ?? 0
            if tokens <= 0 { continue }
            worked.append((cal.component(.weekday, from: d), tokens))
        }
        guard !worked.isEmpty else { return [:] }
        let provisionalAvg = Double(worked.reduce(0) { $0 + $1.tok }) / Double(worked.count)
        let noiseFloor = provisionalAvg * 0.1            // drop sub-10%-of-average ramp/noise days
        let real = worked.filter { Double($0.tok) >= noiseFloor }
        guard !real.isEmpty else { return [:] }
        let activeAvg = Double(real.reduce(0) { $0 + $1.tok }) / Double(real.count)
        guard activeAvg > 0 else { return [:] }
        var sum = [Int: Int](), cnt = [Int: Int]()
        for v in real { sum[v.wd, default: 0] += v.tok; cnt[v.wd, default: 0] += 1 }
        let k = 2.5   // shrinkage: a weekday with n samples is pulled n/(n+k) toward 1
        var factors: [Int: Double] = [:]
        for wd in 1...7 {
            let n = cnt[wd] ?? 0
            guard n > 0 else { factors[wd] = 1; continue }
            let raw = (Double(sum[wd] ?? 0) / Double(n)) / activeAvg
            let shrink = Double(n) / (Double(n) + k)
            // Clamp so a single freak day can't 3x or zero-out the projection.
            factors[wd] = min(2.2, max(0.4, 1 + (raw - 1) * shrink))
        }
        return factors
    }

    /// "Effective days" of usage in [from, to], weighting each hour by the user's
    /// typical activity at that local hour (a full typical day = 1.0), and — when
    /// `weekdayWeighted` — by how heavy each weekday usually is, so a window that
    /// runs from a quiet weekend into busy weekdays projects heavier (and vice
    /// versa). Falls back to plain calendar days when there's no hourly profile.
    /// Cumulative effective days from `from` to `to`, sampled at ~`samples` points
    /// in a SINGLE hour-walk. Building the chart curve this way avoids re-walking
    /// from the start for every point (the old per-point call was the dominant
    /// cost in compute). Weekday + hour weighted; weekday factors computed once.
    func effectiveDaysCurve(_ provider: Provider, from: Date, to: Date,
                            weekdayWeighted: Bool = false, samples: Int = 40) -> [(date: Date, days: Double)] {
        let n = max(1, samples)
        guard to > from else { return [(to, 0)] }
        let span = to.timeIntervalSince(from)
        guard let w = normalizedHourly(provider) else {           // no profile → linear
            let totalDays = span / 86_400
            return (0...n).map { i in let f = Double(i) / Double(n)
                return (from.addingTimeInterval(span * f), totalDays * f) }
        }
        let factors = weekdayWeighted ? weekdayFactors(provider, now: from) : [:]
        let cal = calendar
        let step = span / Double(n)
        var out: [(date: Date, days: Double)] = [(from, 0)]
        var t = from, cum = 0.0, nextSample = from.addingTimeInterval(step), iters = 0
        while t < to && iters < 24 * 60 {
            let hour = cal.component(.hour, from: t)
            let dayFactor = factors[cal.component(.weekday, from: t)] ?? 1
            // dateInterval identifies this occurrence of a repeated autumn hour.
            let hourEnd = cal.dateInterval(of: .hour, for: t)?.end ?? t.addingTimeInterval(3600)
            let segEnd = min(max(hourEnd, t.addingTimeInterval(1)), to)
            let rate = dayFactor * w[hour] / 3600
            while nextSample <= segEnd && out.count <= n {
                out.append((nextSample, cum + rate * nextSample.timeIntervalSince(t))); nextSample = nextSample.addingTimeInterval(step)
            }
            cum += rate * segEnd.timeIntervalSince(t)
            t = segEnd; iters += 1
        }
        if out.last?.date != to { out.append((to, cum)) }
        return out
    }

    /// Total effective days in [from, to] (a single walk via effectiveDaysCurve).
    func effectiveDays(_ provider: Provider, from: Date, to: Date, weekdayWeighted: Bool = false) -> Double {
        effectiveDaysCurve(provider, from: from, to: to, weekdayWeighted: weekdayWeighted, samples: 1).last?.days ?? 0
    }

    private func hourKey(_ ts: String) -> String? {
        guard let date = JSONLines.parseDate(ts) else { return nil }
        return String(format: "%02d", calendar.component(.hour, from: date))
    }

    // MARK: - File discovery

    // MARK: - Current settings (typed assistant metadata, all surfaces)

    // Published independently of the scan queue, just like token aggregates.
    // A forecast can use the last known model while a cold transcript scan runs.
    typealias ClaudeContext = (id: String, at: Date, effort: String?, isMixed: Bool)
    private var modelCache: (at: Date, value: ClaudeContext?)?
    private var modelRefreshPending = false

    /// Return the last published settings immediately. Refresh at most once a
    /// minute on the history queue; quota display never waits for file I/O.
    func latestClaudeContext() -> ClaudeContext? {
        stateLock.lock()
        let cached = modelCache
        let needsRefresh = !modelRefreshPending && (cached.map { Date().timeIntervalSince($0.at) >= 60 } ?? true)
        if needsRefresh { modelRefreshPending = true }
        stateLock.unlock()
        if needsRefresh {
            queue.async { [weak self] in self?.refreshClaudeContext() }
        }
        return cached?.value
    }

    private func refreshClaudeContext() {
        let files = claudeFiles().compactMap { url -> (URL, Date)? in
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let m = attrs?[.modificationDate] as? Date else { return nil }
            return (url, m)
        }.sorted { $0.1 > $1.1 }
        var contexts: [ClaudeContext] = []
        for (url, _) in files.filter({ !$0.0.pathComponents.contains("subagents") }).prefix(20) {
            if let hit = tailContext(url) { contexts.append(hit) }
        }
        var best = contexts.max { $0.at < $1.at }
        if let latest = best {
            best?.isMixed = contexts.contains {
                Date().timeIntervalSince($0.at) <= 900 && $0.at <= Date() &&
                    ($0.id != latest.id || $0.effort != latest.effort)
            }
        }
        stateLock.lock()
        let changed = modelCache?.value?.id != best?.id || modelCache?.value?.at != best?.at
            || modelCache?.value?.effort != best?.effort || modelCache?.value?.isMixed != best?.isMixed
        modelCache = (Date(), best)
        modelRefreshPending = false
        stateLock.unlock()
        if changed {
            DispatchQueue.main.async { [weak self] in self?.onCacheUpdated?() }
        }
    }

    /// Walk a transcript backwards in 256KB chunks (max 4MB) until a line with
    /// `message.model` appears. Tool-result lines can be huge, so a flat tail
    /// read is not enough.
    private func tailContext(_ url: URL) -> ClaudeContext? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd(), size > 0 else { return nil }
        let step: UInt64 = 256 * 1024
        let needle = Data("\"model\"".utf8)
        var offset = size
        var carry = Data()
        while offset > 0, size - offset < 4 * 1024 * 1024 {
            let start = offset > step ? offset - step : 0
            try? fh.seek(toOffset: start)
            guard var chunk = try? fh.read(upToCount: Int(offset - start)) else { break }
            chunk.append(carry)
            var lines = chunk.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
            // The first line of a mid-file chunk is partial — it completes with
            // the previous (earlier) chunk, so carry it over.
            carry = (start > 0 && !lines.isEmpty) ? Data(lines.removeFirst()) : Data()
            for line in lines.reversed() {
                guard line.firstRange(of: needle) != nil,
                      let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      obj["type"] as? String == "assistant",
                      let msg = obj["message"] as? [String: Any],
                      let model = msg["model"] as? String, !model.isEmpty,
                      let ts = obj["timestamp"] as? String,
                      let date = JSONLines.parseDate(ts) else { continue }
                let value: Any?
                if obj.keys.contains("perTurnEffort") { value = obj["perTurnEffort"] }
                else if obj.keys.contains("effort") { value = obj["effort"] }
                else { value = (msg["output_config"] as? [String: Any])?["effort"] }
                let effort = (value as? String).flatMap {
                    ["low", "medium", "high", "xhigh", "max"].contains($0.lowercased()) ? $0.lowercased() : nil
                }
                return (model, date, effort, false)
            }
            offset = start
        }
        return nil
    }

    private func codexFiles() -> [URL] {
        let base = homeDirectory.appendingPathComponent(".codex")
        return jsonl(in: base.appendingPathComponent("sessions"))
            + jsonl(in: base.appendingPathComponent("archived_sessions"))
    }

    private func claudeFiles() -> [URL] {
        jsonl(in: homeDirectory.appendingPathComponent(".claude/projects"))
    }

    private func jsonl(in dir: URL) -> [URL] {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return en.compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" }
    }

    // MARK: - Per-file aggregation (counts only)

    private func aggregateClaude(text: String, seen previous: [String: ClaudeUsage] = [:]) -> Aggregate {
        var byDay: [String: Int] = [:], byHour: [String: Int] = [:], byMinute: [String: Int] = [:]
        var byCost: [String: Double] = [:], minuteCost: [String: Double] = [:]
        var seen = previous
        func add(_ value: ClaudeUsage, sign: Int) {
            let day = dayKey(value.date)
            let hour = String(format: "%02d", calendar.component(.hour, from: value.date))
            let minute = String(Int(value.date.timeIntervalSince1970 / 60))
            byDay[day, default: 0] += sign * value.tokens
            byHour[hour, default: 0] += sign * value.tokens
            byMinute[minute, default: 0] += sign * value.tokens
            byCost[day, default: 0] += Double(sign) * value.cost
            minuteCost[minute, default: 0] += Double(sign) * value.cost
        }
        forEachLine(inText: text) { obj in
            guard let ts = obj["timestamp"] as? String, let date = JSONLines.parseDate(ts) else { return }
            let message = obj["message"] as? [String: Any]
            guard let usage = (message?["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) else { return }
            var value = ClaudeUsage(date: date, input: max(0, int(usage["input_tokens"])),
                                    output: max(0, int(usage["output_tokens"])),
                                    cacheRead: max(0, int(usage["cache_read_input_tokens"])),
                                    cacheWrite: max(0, int(usage["cache_creation_input_tokens"])),
                                    model: (message?["model"] as? String) ?? (obj["model"] as? String))
            guard value.tokens > 0 else { return }
            // Claude's cost-tracking contract deduplicates assistant blocks by message.id.
            // https://code.claude.com/docs/en/agent-sdk/cost-tracking
            // Retain the greatest observed counts as later blocks can finish usage.
            // No identity means no safe deduplication: retain the original additive behaviour.
            if let id = message?["id"] as? String, !id.isEmpty {
                let key = id
                if let old = seen[key] {
                    value.date = old.date
                    value.input = max(old.input, value.input)
                    value.output = max(old.output, value.output)
                    value.cacheRead = max(old.cacheRead, value.cacheRead)
                    value.cacheWrite = max(old.cacheWrite, value.cacheWrite)
                    value.model = old.model ?? value.model
                    add(old, sign: -1)
                }
                seen[key] = value
            }
            add(value, sign: 1)
        }
        return (byDay, byHour, byCost, byMinute, minuteCost, seen)
    }

    private func aggregateCodex(text: String) -> Aggregate {
        var byDay: [String: Int] = [:], byHour: [String: Int] = [:], byMinute: [String: Int] = [:]
        var byCost: [String: Double] = [:], minuteCost: [String: Double] = [:]
        forEachLine(inText: text) { obj in
            guard let ts = obj["timestamp"] as? String, ts.count >= 10,
                  let payload = obj["payload"] as? [String: Any],
                  (payload["type"] as? String) == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let last = info["last_token_usage"] as? [String: Any] else { return }
            let tok = int(last["total_tokens"])
            guard tok > 0 else { return }
            let cachedIn = int(last["cached_input_tokens"])
            let freshIn = max(0, int(last["input_tokens"]) - cachedIn)
            // Codex copies Responses output_tokens; reasoning_output_tokens is its detail subset.
            let out = int(last["output_tokens"])
            let cost = Pricing.cost(Pricing.codexRate,
                                    input: freshIn, output: out, cacheRead: cachedIn, cacheWrite: 0)
            guard let date = JSONLines.parseDate(ts) else { return }
            let day = dayKey(date)
            byDay[day, default: 0] += tok
            byCost[day, default: 0] += cost
            if let h = hourKey(ts) { byHour[h, default: 0] += tok }
            if let d = JSONLines.parseDate(ts) {
                let minute = String(Int(d.timeIntervalSince1970 / 60))
                byMinute[minute, default: 0] += tok
                minuteCost[minute, default: 0] += cost
            }
        }
        return (byDay, byHour, byCost, byMinute, minuteCost, [:])
    }

    private func forEachLine(inText text: String, _ body: ([String: Any]) -> Void) {
        // NDJSON is LF-delimited UTF-8. Splitting bytes avoids walking large
        // transcript bodies as grapheme clusters and preserves Unicode line
        // separators inside valid JSON strings. JSON accepts trailing CR in CRLF.
        for raw in text.utf8.split(separator: 0x0A) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any] else { continue }
            body(obj)
        }
    }

    /// Read up to the observed file size. Commit complete lines only, leaving
    /// an unfinished final line for the next append. A failed or short read
    /// leaves both the previous aggregate and the previous offset untouched.
    private func newText(_ url: URL, from offset: Int, to size: Int) -> (text: String, end: Int)? {
        guard let handle = try? openTranscript(url) else { return nil }
        defer { try? handle.close() }
        do {
            if offset > 0 { try handle.seek(toOffset: UInt64(offset)) }
            let count = size - offset
            guard count > 0 else { return ("", offset) }
            guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
            guard let lastNewline = data.lastIndex(of: 0x0A) else { return ("", offset) }
            let complete = data[...lastNewline]
            return (String(decoding: complete, as: UTF8.self), offset + complete.count)
        } catch {
            return nil
        }
    }

    private func int(_ any: Any?) -> Int {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        return 0
    }

    // MARK: - Date keys

    private func dayKey(_ date: Date) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year!, components.month!, components.day!)
    }

    private func lastDayKeys(_ days: Int, now: Date) -> [String] {
        (0..<days).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: now).map(dayKey)
        }
    }

    // MARK: - Cache persistence

    private struct PersistedCache: Codable {
        var version: Int
        var timeZone: String
        var files: [String: FileAgg]
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode(PersistedCache.self, from: data),
              decoded.version == 2, decoded.timeZone == cachedTimeZone else { return }
        cache = decoded.files
    }

    private func saveCache() {
        guard cacheNeedsSave else { return }
        do {
            let data = try JSONEncoder().encode(PersistedCache(version: 2, timeZone: cachedTimeZone, files: cache))
            try data.write(to: cacheURL, options: .atomic)
            cacheNeedsSave = false
        } catch {
            // Retry the pending write even if the next scan finds no changes.
        }
    }
}

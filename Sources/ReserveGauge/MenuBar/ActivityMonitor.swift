import Foundation
import Combine
import IOKit.ps
import SQLite3

/// Per-tool activity state for the menu-bar orb. Drives one fixed slot per tool.
enum ToolActivity { case idle, working, done }

/// Tracks whether Claude Code or Codex is actively working and surfaces a
/// per-provider `ToolActivity` for the menu-bar orbs (one fixed slot each).
///
/// State is driven by small per-tool records written by the activity hooks:
///   <AppSupport>/ReserveGauge/activity/claude.json
///   <AppSupport>/ReserveGauge/activity/codex.json
/// each `{"state":"working"|"done","ts":<epoch seconds>}`.
///
/// Codex has no native "started" event and writes rollouts into nested dated
/// subfolders, so a top-level directory watch misses the writes. The
/// authoritative Codex "working" signal is therefore a poll of the rollout
/// files' modification times: any rollout touched within `codexActiveWindow`
/// counts as one actively-working Codex agent. The Codex notify wrapper still
/// supplies a "done" record as a supplement.
///
/// Green (`done`) PERSISTS until that tool next starts working; it does not time
/// out. Net rule per provider: working (fresh) > done (persists) > idle (only
/// before the first ever event).
@MainActor
final class ActivityMonitor: ObservableObject {
    @Published private(set) var claudeState: ToolActivity = .idle
    @Published private(set) var codexState: ToolActivity = .idle

    /// Number of actively-working agents per tool (0 when idle/done).
    @Published private(set) var claudeActive: Int = 0
    @Published private(set) var codexActive: Int = 0
    @Published private(set) var antigravityActive: Int = 0
    @Published private(set) var activeSubagents: [Provider: Int] = [:]

    /// A working record older than this is treated as stale (a missed hook),
    /// so a stuck "working" can't pin the orb on forever.
    private let freshnessWindow: TimeInterval = 90
    /// Treat a Codex rollout touched within this window as an active agent. Wide
    /// enough that an agent pausing to think or run a long tool (no rollout writes
    /// for up to ~a minute) isn't dropped from the count.
    private let codexActiveWindow: TimeInterval = 60

    private let activityDir: URL
    private let homeDirectory: URL
    private var claudeSessionsDir: URL {
        activityDir.appendingPathComponent("claude-sessions")
    }
    /// Codex can run under several runtimes, each with its own CODEX_HOME and so
    /// its own sessions tree: the default CLI/app home (~/.codex) and orca, which
    /// runs Codex agents from its own runtime home. We scan whichever exist so
    /// the orb reflects agents wherever they actually run.
    private var codexSessionRoots: [URL] {
        let home = homeDirectory
        return [
            home.appendingPathComponent(".codex/sessions"),
            home.appendingPathComponent("Library/Application Support/orca/codex-runtime-home/home/sessions"),
        ]
    }

    private var activitySource: DispatchSourceFileSystemObject?

    /// Debounce coalesces a burst of file-system events into one recompute.
    private var debounce: DispatchWorkItem?
    /// Coalesced safety timer that expires a stale "working" even with no events.
    private var safetyTimer: Timer?
    /// Polls Codex rollout mtimes (the authoritative Codex "working" signal).
    private var codexPollTimer: Timer?
    /// Current Codex poll cadence. Adaptive on two axes: fast while agents are
    /// active vs slow when idle, AND eased off on battery vs quicker on mains.
    private var codexPollInterval: TimeInterval = 0
    private let codexPollActiveAC: TimeInterval = 1
    private let codexPollActiveBattery: TimeInterval = 2
    private let codexPollIdleAC: TimeInterval = 4
    private let codexPollIdleBattery: TimeInterval = 8

    /// The activity scans walk ~/.codex/sessions, ~/.claude/projects and the
    /// per-session hook records — thousands of files each on a busy machine.
    /// Stat-ing and JSON-parsing those trees on the main actor stalled the menu
    /// bar (and so WindowServer) on every poll, so the walking happens here and
    /// only the three resulting counts hop back to the main actor.
    private let scanQueue = DispatchQueue(label: "app.reservegauge.activity-scan", qos: .utility)
    /// Set while a scan is in flight so a slow scan can't overlap the next tick.
    private var scanInFlight = false

    /// Number of Codex rollouts touched within `codexActiveWindow` at last poll.
    private var codexActiveCount: Int = 0
    /// Number of Claude session transcripts touched within the window at last
    /// poll. Claude Code streams its transcript continuously while generating, so
    /// this is a robust "working" signal that (unlike the one-shot UserPromptSubmit
    /// hook) doesn't go stale during a long turn.
    private var claudePollCount: Int = 0
    /// Fresh `state == working` per-session hook records at the last scan. Cached
    /// because reading them is a directory walk, not a cheap lookup.
    private var claudeHookCount: Int = 0
    private var claudeProjectsDir: URL {
        homeDirectory.appendingPathComponent(".claude/projects")
    }

    /// Fired once for a new completion observed after monitoring began.
    var onDone: ((Provider) -> Void)?

    private var running = false
    private var generation = UUID()
    private struct CompletionObservation {
        var beganAt: Date
        var lastDone: Date?
        var pendingDone = false
    }
    private var completions: [Provider: CompletionObservation] = [:]

    init(activityDirectory: URL = LocalFileStore.activityDirectory,
         homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory())) {
        self.activityDir = activityDirectory
        self.homeDirectory = homeDirectory
    }

    // MARK: - Lifecycle

    func start() {
        guard !running else { return }
        running = true
        LocalFileStore.ensureDirectories()
        // Establish the event baseline before a background transcript scan can delay it.
        recompute()
        startActivityWatch()
        let t = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.running else { return }
                self.recompute()
            }
        }
        t.tolerance = 2   // coalesce the wakeup (battery)
        RunLoop.main.add(t, forMode: .common)
        safetyTimer = t

        scheduleCodexPoll(codexPollIdleAC)
        pollCodexAndRecompute()
    }

    /// True when running on mains power. Defaults to true (quicker) if the power
    /// source can't be read, so a detection hiccup never makes the orb sluggish.
    private func isOnACPower() -> Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String?
        else { return true }
        return type == kIOPSACPowerValue
    }

    /// The poll cadence for the current activity + power state.
    private func desiredCodexInterval() -> TimeInterval {
        let ac = isOnACPower()
        let active = codexActiveCount > 0 || claudePollCount > 0 || antigravityActive > 0
        if active { return ac ? codexPollActiveAC : codexPollActiveBattery }
        return ac ? codexPollIdleAC : codexPollIdleBattery
    }

    /// (Re)create the Codex poll timer at the given cadence.
    private func scheduleCodexPoll(_ interval: TimeInterval) {
        guard interval != codexPollInterval else { return }
        codexPollInterval = interval
        codexPollTimer?.invalidate()
        let cp = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollCodexAndRecompute() }
        }
        cp.tolerance = interval * 0.2   // small while active, looser while idle
        RunLoop.main.add(cp, forMode: .common)
        codexPollTimer = cp
    }

    func stop() {
        guard running else { return }
        running = false
        generation = UUID()
        completions.removeAll()
        debounce?.cancel(); debounce = nil
        safetyTimer?.invalidate(); safetyTimer = nil
        codexPollTimer?.invalidate(); codexPollTimer = nil
        codexPollInterval = 0   // force a fresh schedule on next start()
        stopActivityWatch()
        scanInFlight = false
        codexActiveCount = 0
        claudePollCount = 0
        claudeHookCount = 0
        if claudeState != .idle { claudeState = .idle }
        if codexState != .idle { codexState = .idle }
        if claudeActive != 0 { claudeActive = 0 }
        if codexActive != 0 { codexActive = 0 }
        if antigravityActive != 0 { antigravityActive = 0 }
        if !activeSubagents.isEmpty { activeSubagents = [:] }
    }

    // MARK: - File-system watches

    private func startActivityWatch() {
        let fd = open(activityDir.path, O_EVTONLY)
        guard fd >= 0 else {
            AppLogger.shared.warn("ActivityMonitor: could not open activity dir")
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .attrib],
            queue: DispatchQueue.main)
        src.setEventHandler { [weak self] in self?.scheduleRecompute() }
        // A cancelled watch can finish after start() has created its replacement.
        src.setCancelHandler { close(fd) }
        src.resume()
        activitySource = src
    }

    private func stopActivityWatch() {
        activitySource?.cancel(); activitySource = nil
    }

    private func scheduleRecompute() {
        guard running else { return }
        debounce?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.recompute()
        }
        debounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    // MARK: - Codex rollout poll

    /// Count distinct Codex agents whose rollout was touched within
    /// `codexActiveWindow`. Codex files rollouts in a subfolder by the session's
    /// START date, and a long-lived/resumed agent keeps writing to that old-dated
    /// folder, so we must scan the whole tree, not just today's. Dedup by the
    /// rollout filename (it embeds the session id) so overlapping roots (e.g.
    /// orca's runtime home shadowing ~/.codex) don't double-count.
    nonisolated static func scanCodexActiveCount(roots: [URL], window: TimeInterval) -> Int {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-window)
        var active = Set<String>()
        for root in roots {
            guard let en = fm.enumerator(at: root,
                                         includingPropertiesForKeys: [.contentModificationDateKey],
                                         options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in en {
                // Most sessions are old. Check the prefetched date before extracting the filename.
                guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate, date >= cutoff, url.pathExtension == "jsonl" else { continue }
                let filename = url.lastPathComponent
                if filename.hasPrefix("rollout-") { active.insert(filename) }
            }
        }
        return active.count
    }

    /// Count Claude session transcripts (~/.claude/projects/**/*.jsonl) touched
    /// within the active window. One actively-streaming transcript per working
    /// Claude agent.
    nonisolated static func scanClaudeActiveCount(dir: URL, window: TimeInterval) -> Int {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-window)
        guard let en = fm.enumerator(at: dir,
                                     includingPropertiesForKeys: [.contentModificationDateKey],
                                     options: [.skipsHiddenFiles]) else { return 0 }
        var c = 0
        for case let url as URL in en {
            guard let d = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate, d >= cutoff, url.pathExtension == "jsonl" else { continue }
            c += 1
        }
        return c
    }

    struct T3Activity: Equatable {
        var running: [Provider: Int] = [:]
        var subagents: [Provider: Int] = [:]
    }

    nonisolated static func scanT3Activity(stateDirectory: URL) -> T3Activity {
        // The exclusive lock disappears when the T3 server exits, even if
        // its database still contains unfinished runs.
        var owner: OpaquePointer?
        defer { sqlite3_close(owner) }
        let lockPath = stateDirectory.appendingPathComponent("server-owner.sqlite").path
        guard sqlite3_open_v2(lockPath, &owner, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_exec(owner, "SELECT name FROM sqlite_master LIMIT 1", nil, nil, nil) == SQLITE_BUSY else { return .init() }

        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        let databasePath = stateDirectory.appendingPathComponent("statev2.sqlite").path
        guard sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return .init() }

        let activeRuns = """
            SELECT DISTINCT provider, thread_id FROM orchestration_v2_projection_runs
            WHERE status IN ('starting', 'running') AND completed_at IS NULL
            """
        // A T3-managed child can appear in both tables. Count it as a subagent
        // while excluding its thread from the parent-run count.
        let withSubagents = """
            WITH active_runs AS (\(activeRuns)), active_children AS (
                SELECT DISTINCT provider, child_thread_id,
                       CASE WHEN child_thread_id IS NULL THEN 'native:' || subagent_id
                            ELSE 'thread:' || child_thread_id END AS agent
                FROM orchestration_v2_projection_subagents
                WHERE status = 'running' AND completed_at IS NULL
            ),
            totals AS (
                SELECT provider, COUNT(*) AS running, 0 AS children FROM active_runs r
                WHERE NOT EXISTS (
                    SELECT 1 FROM active_children c
                    WHERE c.provider = r.provider AND c.child_thread_id = r.thread_id
                )
                GROUP BY provider
                UNION ALL
                SELECT provider, COUNT(DISTINCT agent), COUNT(DISTINCT agent) FROM active_children GROUP BY provider
            )
            SELECT provider, SUM(running), SUM(children) FROM totals GROUP BY provider
            """
        let runsOnly = "SELECT provider, COUNT(*), 0 FROM (\(activeRuns)) GROUP BY provider"
        let providers: [String: Provider] = ["codex": .codex, "claudeAgent": .claude, "antigravity": .antigravity]

        func read(_ sql: String) -> T3Activity? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            var output = T3Activity()
            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                if let name = sqlite3_column_text(statement, 0), let provider = providers[String(cString: name)] {
                    output.running[provider] = Int(sqlite3_column_int64(statement, 1))
                    let children = Int(sqlite3_column_int64(statement, 2))
                    if children > 0 { output.subagents[provider] = children }
                }
                result = sqlite3_step(statement)
            }
            return result == SQLITE_DONE ? output : nil
        }

        // Older T3 schemas can still supply root-run activity.
        return read(withSubagents) ?? read(runsOnly) ?? .init()
    }

    nonisolated static func scanHookSubagents(dir: URL, now: Date = Date()) -> Int {
        // Limit the lifetime of an orphaned start marker after a provider crash.
        let cutoff = now.addingTimeInterval(-3600)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return entries.filter { url in
            guard url.pathExtension == "json",
                  let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  info.isRegularFile == true, let modified = info.contentModificationDate else { return false }
            return modified >= cutoff && modified <= now
        }.count
    }

    private func pollCodexAndRecompute() {
        guard running, !scanInFlight else { return }
        scanInFlight = true
        let scanGeneration = generation
        let roots = codexSessionRoots
        let transcriptDir = claudeProjectsDir
        let hookDir = claudeSessionsDir
        let subagentDir = activityDir.appendingPathComponent("subagents")
        let window = codexActiveWindow
        let freshness = freshnessWindow
        let t3Directory = homeDirectory.appendingPathComponent(".t3/userdata")
        scanQueue.async { [weak self] in
            let codex = ActivityMonitor.scanCodexActiveCount(roots: roots, window: window)
            let transcripts = ActivityMonitor.scanClaudeActiveCount(dir: transcriptDir, window: window)
            let hooks = ActivityMonitor.scanClaudeHookCount(dir: hookDir, freshness: freshness)
            let t3 = ActivityMonitor.scanT3Activity(stateDirectory: t3Directory)
            let claudeChildren = ActivityMonitor.scanHookSubagents(dir: subagentDir.appendingPathComponent("claude"))
            let codexChildren = ActivityMonitor.scanHookSubagents(dir: subagentDir.appendingPathComponent("codex"))
            var subagents = t3.subagents
            for (provider, count) in [(Provider.claude, claudeChildren), (.codex, codexChildren)] where count > 0 {
                subagents[provider] = max(count, subagents[provider, default: 0])
            }
            let visibleSubagents = subagents
            Task { @MainActor in
                guard let self, self.running, self.generation == scanGeneration else { return }
                self.scanInFlight = false
                // A T3 run can also write a CLI transcript. Use the larger
                // count so the same work cannot count twice across sources.
                self.codexActiveCount = max(codex, t3.running[.codex, default: 0], codexChildren)
                self.claudePollCount = max(transcripts, t3.running[.claude, default: 0], claudeChildren)
                if self.activeSubagents != visibleSubagents { self.activeSubagents = visibleSubagents }
                let antigravity = t3.running[.antigravity, default: 0]
                if self.antigravityActive != antigravity { self.antigravityActive = antigravity }
                self.claudeHookCount = hooks
                // Adaptive cadence: fast while active / slow when idle, eased on battery.
                self.scheduleCodexPoll(self.desiredCodexInterval())
                self.recompute()
            }
        }
    }

    // MARK: - State computation

    private struct Record { var state: RecordState; var ts: Date }
    private enum RecordState: String { case working, done }

    private func readRecords() -> [Provider: Record] {
        var out: [Provider: Record] = [:]
        for provider in Provider.allCases {
            let url = activityDir.appendingPathComponent("\(provider.rawValue).json")
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stateRaw = obj["state"] as? String,
                  let state = RecordState(rawValue: stateRaw),
                  let ts = (obj["ts"] as? NSNumber)?.doubleValue else { continue }
            out[provider] = Record(state: state, ts: Date(timeIntervalSince1970: ts))
        }
        return out
    }

    /// A hook record only means anything inside `freshnessWindow`, so one this
    /// old is dead weight. One file lands per Claude session and nothing else
    /// removes them, so without pruning the directory — and this walk — grows
    /// without limit.
    private nonisolated static let hookRecordRetention: TimeInterval = 24 * 3600

    /// Count Claude per-session files in `state == working` whose ts is within
    /// the freshness window. Stale or done sessions are ignored.
    ///
    /// A record inside the freshness window was necessarily written inside it, so
    /// the file's mtime rules out almost every candidate before we open it. Without
    /// that gate this opened and JSON-parsed every file in the directory on every
    /// poll. Records past the retention cut-off are pruned as we pass them.
    private nonisolated static func scanClaudeHookCount(dir: URL, freshness: TimeInterval) -> Int {
        let fm = FileManager.default
        let now = Date()
        let cutoff = now.addingTimeInterval(-freshness)
        let pruneBefore = now.addingTimeInterval(-hookRecordRetention)
        guard let files = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var count = 0
        for url in files where url.pathExtension == "json" {
            guard let mtime = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate else { continue }
            if mtime < pruneBefore { try? fm.removeItem(at: url); continue }
            guard mtime >= cutoff else { continue }
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stateRaw = obj["state"] as? String, stateRaw == "working",
                  let ts = (obj["ts"] as? NSNumber)?.doubleValue else { continue }
            if now.timeIntervalSince(Date(timeIntervalSince1970: ts)) < freshness { count += 1 }
        }
        return count
    }

    func recompute(now: Date = Date()) {
        let records = readRecords()

        // Active counts come from the live sources (per-session files / mtime
        // poll), not the single aggregate record.
        // Claude working = transcript actively streaming (robust on long turns),
        // falling back to the per-session hook count if transcripts aren't found.
        let claudeCount = max(claudePollCount, claudeHookCount)
        let codexCount = codexActiveCount

        // Each provider's slot is computed independently.
        //   working: an active agent right now (count >= 1), OR a fresh
        //            single-aggregate working record (covers the no-session_id
        //            case for Claude).
        //   done:    persists until superseded by working.
        //   idle:    only before the first ever event.
        func compute(_ provider: Provider, activeCount: Int) -> ToolActivity {
            if activeCount >= 1 { return .working }
            if let rec = records[provider], rec.state == .working,
               now.timeIntervalSince(rec.ts) < freshnessWindow { return .working }
            if let rec = records[provider], rec.state == .done { return .done }
            return .idle
        }

        let newClaude = compute(.claude, activeCount: claudeCount)
        let newCodex = compute(.codex, activeCount: codexCount)

        // Publish active counts (0 unless that slot is working).
        let cl = newClaude == .working ? max(1, claudeCount) : 0
        let cx = newCodex == .working ? max(1, codexCount) : 0
        if claudeActive != cl { claudeActive = cl }
        if codexActive != cx { codexActive = cx }

        transition(.claude, to: newClaude, record: records[.claude], now: now)
        transition(.codex, to: newCodex, record: records[.codex], now: now)
    }

    private func transition(_ provider: Provider, to newState: ToolActivity,
                            record: Record?, now: Date) {
        let firstRead = completions[provider] == nil
        var observation = completions[provider] ?? CompletionObservation(beganAt: now)
        // Restored records set the baseline without notifying. Later done records
        // are events even if a short turn's working record fell inside the debounce.
        if let record, record.state == .done {
            let newer = observation.lastDone.map { record.ts > $0 } ?? true
            if !firstRead, newer, record.ts >= observation.beganAt, record.ts <= now {
                observation.pendingDone = true
            }
            if newer { observation.lastDone = record.ts }
        }
        let current = provider == .claude ? claudeState : codexState
        if newState == .done {
            if observation.pendingDone { onDone?(provider) }
            observation.pendingDone = false
        }
        completions[provider] = observation
        guard newState != current else { return }
        if provider == .claude { claudeState = newState } else { codexState = newState }
    }
}

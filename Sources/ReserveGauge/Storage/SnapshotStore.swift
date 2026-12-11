import Foundation

/// Append-only NDJSON snapshot store with query + pruning support.
/// Thread-safe via an internal serial queue. Cooperating bridge processes share
/// a stable sidecar lock, which survives atomic snapshot-file replacement.
final class SnapshotStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "reservegauge.snapshotstore")
    private let url: URL

    init(url: URL = LocalFileStore.snapshotsURL) {
        self.url = url
        LocalFileStore.ensureDirectories()
    }

    // MARK: - Write

    func append(_ snapshot: UsageSnapshot) {
        queue.sync {
            guard let lock = acquireLock(LOCK_EX) else { return }
            defer { releaseLock(lock) }
            guard let line = try? JSONLines.encodeLine(snapshot) else { return }
            appendAtomically(Data((line + "\n").utf8))
        }
    }

    /// Append using O_APPEND so this app and the Claude status-line bridge (a
    /// separate process that also appends to this file) can never clobber each
    /// other's rows. A seek-to-end + write is NOT atomic across processes: the
    /// bridge could append between our seek and our write, and our write would
    /// overwrite its rows. O_APPEND makes the kernel place every write at EOF.
    private func appendAtomically(_ data: Data) {
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else {
            // Failure to open for append is not permission to replace the file.
            // An atomic write can succeed against a read-only file when its
            // parent is writable, erasing all history with this one new row.
            AppLogger.shared.error("Snapshot append failed (errno \(errno)); existing history preserved.")
            return
        }
        defer { close(fd) }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var ptr = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = write(fd, ptr, remaining)
                if written < 0 && errno == EINTR { continue }
                if written <= 0 {
                    AppLogger.shared.error("Snapshot write failed (errno \(errno)); incomplete tail retained.")
                    break
                }
                ptr = ptr.advanced(by: written)
                remaining -= written
            }
        }
    }

    func append(_ snapshots: [UsageSnapshot]) {
        for s in snapshots { append(s) }
    }

    /// Never unlink this lock: locking the NDJSON inode itself is not sufficient
    /// because an atomic rewrite replaces it. Bound waits so a stuck external
    /// writer cannot freeze a provider or UI read indefinitely.
    private func acquireLock(_ mode: Int32, wait: Bool = true) -> Int32? {
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            AppLogger.shared.error("Snapshot lock unavailable (errno \(errno)); history preserved.")
            return nil
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.5
        while flock(fd, mode | LOCK_NB) != 0 {
            let code = errno
            guard wait, (code == EWOULDBLOCK || code == EINTR),
                  ProcessInfo.processInfo.systemUptime < deadline else {
                close(fd)
                if wait { AppLogger.shared.error("Snapshot lock busy or failed; history preserved. Retry on the next refresh.") }
                return nil
            }
            usleep(10_000)
        }
        return fd
    }

    private func releaseLock(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    // MARK: - Read

    private var cache: [UsageSnapshot] = []
    private var cachedBytes = 0                 // file bytes already decoded into `cache`
    private var cachedMtime: TimeInterval = 0
    private var cachedFileNumber: UInt64?
    private var cacheVersion: UInt64 = 0

    func all() -> [UsageSnapshot] {
        queue.sync { allLocked() }
    }

    /// Return cached snapshots alongside a monotonic version that advances on
    /// every cache mutation (append, rewrite, prune, compact, removal, reset).
    func allWithVersion() -> (snapshots: [UsageSnapshot], version: UInt64) {
        queue.sync { (allLocked(), cacheVersion) }
    }

    private func allLocked() -> [UsageSnapshot] {
        guard let lock = acquireLock(LOCK_SH) else { return cache }
        defer { releaseLock(lock) }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? Int) ?? 0
        let fileNumber = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
        let sameFile = fileNumber != nil && fileNumber == cachedFileNumber
        if sameFile, size == cachedBytes, mtime == cachedMtime { return cache }

        // The store is append-only (this app and the bridge both O_APPEND), so
        // when it has only grown, decode JUST the new tail bytes instead of the
        // whole file — re-decoding every line on every snapshot write was the
        // dominant CPU cost. A shrink or atomic replacement (even a larger
        // one, or one with identical size/mtime) needs a full read.
        if sameFile, size > cachedBytes, cachedBytes > 0,
           let fh = try? FileHandle(forReadingFrom: url) {
            defer { try? fh.close() }
            guard (try? fh.seek(toOffset: UInt64(cachedBytes))) != nil else { return cache }
            if let data = try? fh.readToEnd(), let lastNL = data.lastIndex(of: 0x0A) {
                let complete = data[...lastNL]   // whole lines only; leave any partial tail
                cache.append(contentsOf: JSONLines.decodeLines(UsageSnapshot.self,
                                                               from: String(decoding: complete, as: UTF8.self)))
                cachedBytes += complete.count
                cacheVersion &+= 1
            }
            cachedMtime = mtime
            return cache
        }

        // Cold start, or the file shrank / was rewritten: full decode.
        guard let data = try? Data(contentsOf: url) else {
            if !cache.isEmpty { cacheVersion &+= 1 }
            cache = []; cachedBytes = 0; cachedMtime = mtime; cachedFileNumber = nil; return []
        }
        // A concurrent writer may be mid-row (or mid-UTF-8 character).
        // Advance only through the last newline, exactly like a warm read,
        // so the next read can recover the entire unfinished record.
        let complete = data.lastIndex(of: 0x0A).map { data[...$0] } ?? Data()
        cache = JSONLines.decodeLines(UsageSnapshot.self, from: String(decoding: complete, as: UTF8.self))
        cachedBytes = complete.count; cachedMtime = mtime; cachedFileNumber = fileNumber
        cacheVersion &+= 1
        return cache
    }

    func snapshots(provider: Provider, window: WindowKind) -> [UsageSnapshot] {
        all()
            .filter { $0.provider == provider && $0.windowKind == window }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func snapshots(provider: Provider, window: WindowKind, since: Date) -> [UsageSnapshot] {
        snapshots(provider: provider, window: window).filter { $0.timestamp >= since }
    }

    func latest(provider: Provider, window: WindowKind, limitId: String? = nil) -> UsageSnapshot? {
        // Provider polls need only the latest row, not an allocated/sorted copy
        // of the full history. Preserve the last-appended winner for equal times.
        var latest: UsageSnapshot?
        for snapshot in all() where snapshot.provider == provider && snapshot.windowKind == window
            && (limitId == nil || snapshot.limitId == limitId) {
            if latest.map({ snapshot.timestamp >= $0.timestamp }) ?? true { latest = snapshot }
        }
        return latest
    }

    /// All distinct (provider, window) pairs present in storage.
    func availableSeries() -> [(Provider, WindowKind)] {
        var seen = Set<String>()
        var result: [(Provider, WindowKind)] = []
        for s in all() {
            let key = "\(s.provider.rawValue)-\(s.windowKind.rawValue)"
            if seen.insert(key).inserted {
                result.append((s.provider, s.windowKind))
            }
        }
        return result
    }

    // MARK: - Maintenance

    /// Drop snapshots older than `days`. Rewrites the file atomically.
    func prune(retentionDays: Int) {
        maintain(retentionDays: retentionDays, deduplicate: false)
    }

    /// Drop snapshots older than `retentionDays` AND collapse runs of identical
    /// consecutive snapshots per window (same usage, reset, effort, model), keeping
    /// every change-point plus a ~5-min heartbeat. This reclaims a store bloated by
    /// the old unconditional-write path down to its actual information content.
    func compact(retentionDays: Int) {
        maintain(retentionDays: retentionDays, deduplicate: true)
    }

    private func maintain(retentionDays: Int, deduplicate: Bool) {
        queue.sync {
            // Existing installs keep a copied bridge. Until it is repaired, that
            // older script does not honour the lock; preserve history rather than
            // race it. No provider config or installed script is changed here.
            let bridgeURL = url.deletingLastPathComponent()
                .appendingPathComponent("reservegauge-claude-statusline-bridge.py")
            if FileManager.default.fileExists(atPath: bridgeURL.path) {
                guard let script = try? String(contentsOf: bridgeURL, encoding: .utf8),
                      script.contains("RESERVEGAUGE_SNAPSHOT_LOCK_V1") else {
                    AppLogger.shared.error("Snapshot maintenance deferred: repair the Claude bridge to enable coordinated retention.")
                    return
                }
            }
            // Prune and compact must both lock from read through replacement.
            // Maintenance is optional: skip this pass when a writer is busy.
            guard let lock = acquireLock(LOCK_EX, wait: false) else { return }
            defer { releaseLock(lock) }
            guard let data = try? Data(contentsOf: url) else { return }
            // A legacy writer or interrupted write may have left an unfinished
            // record. Never erase it as a side effect of retention/compaction.
            guard data.isEmpty || data.last == 0x0A else { return }
            let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
            // Opaque rows can come from a newer schema or a damaged writer.
            // Retain their exact bytes, but still maintain recognised history.
            var decoded: [(snapshot: UsageSnapshot, raw: Data)] = []
            var opaque = Data()
            for line in data.split(separator: 0x0A) {
                guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { continue }
                if let snapshot = try? JSONLines.decoder.decode(UsageSnapshot.self, from: Data(line)) {
                    decoded.append((snapshot, Data(line)))
                } else {
                    opaque.append(contentsOf: line)
                    opaque.append(0x0A)
                }
            }
            let recent = decoded
                .filter { $0.snapshot.timestamp >= cutoff }
                .sorted { $0.snapshot.timestamp < $1.snapshot.timestamp }
            var lastKept: [String: UsageSnapshot] = [:]
            var codexFiveHourByAccount: [String: Bool] = [:]
            var claudeWeeklyByAccount: [String: UsageSnapshot] = [:]
            var kept: [UsageSnapshot] = []
            var bodyData = Data()
            for row in recent {
                let s = row.snapshot
                let key = s.provider == .antigravity
                    ? "\(s.provider.rawValue)-\(s.windowKind.rawValue)-\(s.limitId ?? "")"
                    : "\(s.provider.rawValue)-\(s.windowKind.rawValue)"
                var availabilityChanged = false
                if s.provider == .codex, let account = s.accountKey, let present = s.codexHasFiveHourLimit {
                    availabilityChanged = codexFiveHourByAccount.updateValue(present, forKey: account) != present
                }
                if deduplicate, !availabilityChanged, let p = lastKept[key], p.sameContent(as: s),
                   s.timestamp.timeIntervalSince(p.timestamp) < 300,
                   !s.restoresClaudeFiveHour(since: p, weekly: s.accountKey.flatMap { claudeWeeklyByAccount[$0] }) { continue }
                if s.provider == .claude, s.source == "claude.oauth", s.windowKind == .sevenDay, let account = s.accountKey {
                    claudeWeeklyByAccount[account] = s
                }
                kept.append(s); lastKept[key] = s
                // Keep fields this version does not understand, including future
                // optional fields in an otherwise readable snapshot.
                bodyData.append(row.raw)
                bodyData.append(0x0A)
            }
            // The bridge opens the data file only AFTER acquiring this lock, so
            // an append cannot land on the replaced inode or in a recapture gap.
            bodyData.append(opaque)
            guard (try? bodyData.write(to: url, options: .atomic)) != nil else { return }
            cache = kept
            cachedBytes = bodyData.count
            cacheVersion &+= 1
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            cachedMtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            cachedFileNumber = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    /// Wipe all local history.
    @discardableResult
    func reset() -> Bool {
        queue.sync {
            guard let lock = acquireLock(LOCK_EX) else { return false }
            defer { releaseLock(lock) }
            do {
                try Data().write(to: url, options: .atomic)
                cache = []
                cachedBytes = 0
                cachedMtime = 0
                cachedFileNumber = nil
                cacheVersion &+= 1
                return true
            } catch {
                AppLogger.shared.error("Could not reset local history: \(error.localizedDescription)")
                return false
            }
        }
    }

    // MARK: - Export

    /// Write all snapshots to a CSV file and return its URL.
    func exportCSV(to destination: URL? = nil) -> URL? {
        let dest = destination ?? LocalFileStore.baseDirectory.appendingPathComponent("reservegauge-export.csv")
        let iso = ISO8601DateFormatter()
        func cell(_ s: String?) -> String {
            guard let s, !s.isEmpty else { return "" }
            return s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") ? "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\"" : s
        }
        var rows = ["timestamp,provider,window,usedPercent,remainingPercent,resetAt,model,effort,speed,plan,source,confidence,limitId,limitName,windowStart,accountKey"]
        for s in all().sorted(by: { $0.timestamp < $1.timestamp }) {
            rows.append([
                iso.string(from: s.timestamp),
                s.provider.rawValue,
                s.windowKind.rawValue,
                String(s.usedPercent),
                String(s.remainingPercent),
                s.resetAt.map { iso.string(from: $0) } ?? "",
                cell(s.modelDisplayName ?? s.modelId),
                cell(s.effortLevel),
                cell(s.speedMode),
                cell(s.planType),
                cell(s.source),
                s.sourceConfidence.rawValue,
                cell(s.limitId),
                cell(s.limitName),
                s.windowStart.map { iso.string(from: $0) } ?? "",
                cell(s.accountKey)
            ].joined(separator: ","))
        }
        do {
            try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: dest, options: .atomic)
            return dest
        } catch {
            AppLogger.shared.error("CSV export failed: \(error.localizedDescription)")
            return nil
        }
    }
}

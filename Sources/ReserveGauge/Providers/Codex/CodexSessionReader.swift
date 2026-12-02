import Foundation

/// Read typed turn context, never model/effort text embedded in messages or
/// tool output. An internal review rollout cannot stand in for a user session.
enum CodexSessionReader {
    struct Live {
        var model: String?
        var effort: String?
        var serviceTier: String? = nil
        var capturedAt: Date? = nil
        var isMixed = false
    }
    private static let cacheLock = NSLock()
    private static var cached: Live?
    private static var cachedAt = Date.distantPast
    private static let ttl: TimeInterval = 60

    static var cachedLatest: Live? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let at = cached?.capturedAt, Date().timeIntervalSince(at) <= 3600 else { return nil }
        return cached
    }
    private static var sessionsDir: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/sessions")
    }
    static func latest() -> Live? {
        cacheLock.lock()
        if Date().timeIntervalSince(cachedAt) < ttl {
            let value = cached; cacheLock.unlock(); return value
        }
        cacheLock.unlock()
        let fresh = read()
        cacheLock.lock(); cached = fresh; cachedAt = Date(); cacheLock.unlock()
        return fresh
    }

    static func read(in directory: URL = sessionsDir, now: Date = Date()) -> Live? {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                     options: [.skipsHiddenFiles]) else { return nil }
        let files = en.compactMap { value -> (URL, Date)? in
            guard let url = value as? URL, url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("rollout-"),
                  let at = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(at) <= 3600 else { return nil }
            return (url, at)
        }.sorted { $0.1 > $1.1 }
        var contexts: [Live] = []
        for (url, _) in files.prefix(20) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let header = (try? handle.read(upToCount: 1_048_576)) ?? Data()
            if let line = header.split(separator: 10).first,
               let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
               record["type"] as? String == "session_meta",
               let payload = record["payload"] as? [String: Any] {
                if (payload["source"] as? [String: Any])?["subagent"] != nil
                    || payload["source"] as? String == "subagent" { continue }
            }
            guard let size = try? handle.seekToEnd() else { continue }
            try? handle.seek(toOffset: size > 4_194_304 ? size - 4_194_304 : 0)
            guard let data = try? handle.readToEnd() else { continue }
            for line in data.split(separator: 10).reversed() {
                guard line.range(of: Data("\"turn_context\"".utf8)) != nil,
                      let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      record["type"] as? String == "turn_context" else { continue }
                // The latest turn supersedes older settings even when incomplete.
                guard let payload = record["payload"] as? [String: Any],
                      let stamp = record["timestamp"] as? String,
                      let at = parseDate(stamp), at <= now, now.timeIntervalSince(at) <= 3600,
                      let model = payload["model"] as? String, !model.isEmpty,
                      model != "codex-auto-review" else { break }
                let rawEffort = (payload["effort"] ?? payload["reasoning_effort"]) as? String
                let effort = rawEffort.flatMap { ["minimal","low","medium","high","xhigh"].contains($0.lowercased()) ? $0.lowercased() : nil }
                contexts.append(Live(model: model, effort: effort, serviceTier: payload["service_tier"] as? String,
                                     capturedAt: at))
                break
            }
        }
        guard var latest = contexts.max(by: { $0.capturedAt! < $1.capturedAt! }) else { return nil }
        latest.isMixed = contexts.contains {
            now.timeIntervalSince($0.capturedAt!) <= 900 &&
                ($0.model != latest.model || $0.effort != latest.effort || $0.serviceTier != latest.serviceTier)
        }
        return latest
    }

    private static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

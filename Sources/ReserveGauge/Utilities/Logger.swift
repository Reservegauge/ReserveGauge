import Foundation

/// Minimal local file logger. Redacts tokens, auth URLs and emails.
/// Writes to ~/Library/Application Support/ReserveGauge/logs/app.log.
final class AppLogger: @unchecked Sendable {
    static let shared = AppLogger()

    private let queue = DispatchQueue(label: "reservegauge.logger")
    private let fileURL: URL
    private let formatter: DateFormatter

    private let errorLock = NSLock()
    private var storedError: String?
    var lastError: String? {
        errorLock.lock(); defer { errorLock.unlock() }
        return storedError
    }

    private init() {
        fileURL = LocalFileStore.logsDirectory.appendingPathComponent("app.log")
        formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        LocalFileStore.ensureDirectories()
    }

    func info(_ message: String) { write("INFO", message) }
    func warn(_ message: String) { write("WARN", message) }

    func error(_ message: String) {
        errorLock.lock()
        storedError = Self.redact(message)
        errorLock.unlock()
        write("ERROR", message)
    }

    private func write(_ level: String, _ message: String) {
        let safeMessage = Self.redact(message)
        queue.async { [self] in
            let line = "[\(formatter.string(from: Date()))] \(level) \(safeMessage)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    /// Best-effort redaction of secrets for logs/diagnostics.
    static func redact(_ text: String) -> String {
        var out = text
        let patterns: [(String, String)] = [
            (#"(?i)\b(?:gh[pousr]_|github_pat_)[A-Za-z0-9_]+"#, "<token>"),
            (#"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, "<token>"),
            (#"(?i)\bBearer\s+[^\s,;\"]+"#, "Bearer <token>"),
            ("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", "<email>"),
            ("(?i)(sk|pk|tok|key|bearer|secret)[-_a-z0-9]{8,}", "<token>"),
            ("https?://[^\\s]*?(code|token|verify|auth)[^\\s]*", "<auth-url>")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(out.startIndex..., in: out)
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: replacement)
            }
        }
        return out
    }
}

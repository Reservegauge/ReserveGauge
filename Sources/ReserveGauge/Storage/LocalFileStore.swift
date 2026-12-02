import Foundation

/// Resolves the on-disk locations ReserveGauge uses. Local-only, no backend.
enum LocalFileStore {
    static var baseDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["RESERVEGAUGE_DATA_DIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("ReserveGauge Source", isDirectory: true)
    }

    static var snapshotsURL: URL { baseDirectory.appendingPathComponent("snapshots.ndjson") }
    static var settingsURL: URL { baseDirectory.appendingPathComponent("settings.json") }
    static var logsDirectory: URL { baseDirectory.appendingPathComponent("logs", isDirectory: true) }
    /// Per-tool activity state files (claude.json / codex.json) the activity
    /// monitor watches for the menu-bar orb.
    static var activityDirectory: URL { baseDirectory.appendingPathComponent("activity", isDirectory: true) }

    /// Create the directory tree if needed. Safe to call repeatedly.
    static func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: activityDirectory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: snapshotsURL.path) {
            fm.createFile(atPath: snapshotsURL.path, contents: Data())
        }
    }
}

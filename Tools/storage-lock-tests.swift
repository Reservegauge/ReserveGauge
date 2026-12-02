import Foundation

// Test-only adapters keep every path inside the runner's temporary directory.
enum LocalFileStore {
    static var snapshotsURL: URL { URL(fileURLWithPath: CommandLine.arguments[1]) }
    static var baseDirectory: URL { snapshotsURL.deletingLastPathComponent() }
    static func ensureDirectories() {
        try! FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }
}
final class AppLogger {
    static let shared = AppLogger()
    func error(_ message: String) { print("TEST LOG · \(message)") }
}

@main
enum StorageLockDriver {
    static func main() throws {
        guard CommandLine.arguments.count >= 3 else { exit(2) }
        let store = SnapshotStore()
        let action = CommandLine.arguments[2]
        try Data().write(to: LocalFileStore.snapshotsURL.appendingPathExtension("ready"))
        switch action {
        case "append":
            let count = CommandLine.arguments.count > 3 ? Int(CommandLine.arguments[3]) ?? 1 : 1
            for i in 0..<count {
                store.append(UsageSnapshot(provider: .codex, timestamp: Date(),
                    windowKind: .fiveHour, usedPercent: Double(i % 100),
                    resetAt: Date().addingTimeInterval(3600), windowDurationMins: 300,
                    source: "lock-test-\(i)"))
                if count > 1 { usleep(1000) }
            }
        case "compact": store.compact(retentionDays: 1)
        case "prune": store.prune(retentionDays: 1)
        case "reset": store.reset()
        case "read": print("COUNT=\(store.all().count)")
        default: exit(2)
        }
    }
}

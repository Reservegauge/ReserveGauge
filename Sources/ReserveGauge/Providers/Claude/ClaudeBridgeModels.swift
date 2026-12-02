import Foundation

/// Describes the state of the Claude status-line bridge installation.
struct ClaudeBridgeStatus {
    enum State {
        case notInstalled
        case installed          // ReserveGauge bridge is the active statusLine
        case wrapping           // bridge wraps a previous statusLine command
        case foreign            // a non-ReserveGauge statusLine exists, untouched
        case error(String)
    }
    var state: State
    var previousCommand: String?
}

/// Resolves Claude config paths.
enum ClaudePaths {
    static var claudeDir: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude")
    }
    static var settingsURL: URL { claudeDir.appendingPathComponent("settings.json") }

    /// Where ReserveGauge keeps its copy of the bridge script for installation.
    static var installedBridgeURL: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("reservegauge-claude-statusline-bridge.py")
    }
}

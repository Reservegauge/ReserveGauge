import Foundation

/// Installs/repairs/uninstalls the ReserveGauge Claude status-line bridge.
///
/// Safety guarantees:
///  - never silently overwrites an existing statusLine command;
///  - backs up ~/.claude/settings.json before any change;
///  - if a previous command exists, the bridge *wraps* it (forwards stdin and
///    prints its output), preserving the user's existing status line;
///  - uninstall restores the previous command exactly.
enum ClaudeStatusLineBridgeInstaller {

    struct Outcome {
        var status: ClaudeBridgeStatus
        var message: String
    }

    private static let marker = "reservegauge-claude-statusline-bridge"

    /// Sidecar file the bridge reads to discover a wrapped previous command.
    static var prevCommandURL: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("claude-prev-statusline.json")
    }

    // MARK: - Status

    static func currentStatus() -> ClaudeBridgeStatus {
        guard SourceDistribution.allowsBundledIntegrations else {
            return ClaudeBridgeStatus(state: .notInstalled, previousCommand: nil)
        }
        guard let settings = readSettings(),
              let statusLine = settings["statusLine"] as? [String: Any],
              let command = statusLine["command"] as? String else {
            return ClaudeBridgeStatus(state: .notInstalled, previousCommand: nil)
        }
        if command.contains(marker) {
            let prev = readPreviousCommand()
            return ClaudeBridgeStatus(state: prev == nil ? .installed : .wrapping, previousCommand: prev)
        }
        return ClaudeBridgeStatus(state: .foreign, previousCommand: command)
    }

    // MARK: - Install

    static func install() -> Outcome {
        guard SourceDistribution.allowsBundledIntegrations else {
            return failure("Provider configuration is disabled in local source builds.")
        }
        let original: Data?
        do { original = try ActivityConfigFile.read(ClaudePaths.settingsURL) }
        catch { return failure("Claude settings could not be read. No settings were changed.") }
        let existing = original.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if original != nil, existing == nil {
            return failure("Claude settings could not be read as a JSON object. No settings were changed.")
        }
        var settings = existing ?? [:]
        let statusLine = settings["statusLine"] as? [String: Any]
        if settings["statusLine"] != nil,
           statusLine?["command"] as? String == nil || statusLine?["type"] as? String != "command" {
            return failure("This Claude status-line format is not supported. No settings were changed.")
        }
        let currentCommand = statusLine?["command"] as? String
        let alreadyInstalled = currentCommand?.contains(marker) == true
        let hasPrevious = FileManager.default.fileExists(atPath: prevCommandURL.path)
        if hasPrevious, !alreadyInstalled {
            return failure("A saved status-line restoration record already exists. No settings were changed; resolve it before installing another wrapper.")
        }
        if hasPrevious, readPreviousStatusLine() == nil {
            return failure("The saved status-line restoration record is unreadable. No settings were changed.")
        }
        LocalFileStore.ensureDirectories()
        guard let bridgePath = deployBridgeScript() else {
            return Outcome(status: .init(state: .error("Bundle script missing"), previousCommand: nil),
                           message: "Could not locate the bundled bridge script.")
        }

        var previous = alreadyInstalled ? readPreviousCommand() : nil
        var createdRestoration: Data?
        if let statusLine, let command = currentCommand, !alreadyInstalled {
            previous = command
            guard let record = writePreviousStatusLine(statusLine) else {
                return failure("Could not save your existing status line. No settings were changed.")
            }
            createdRestoration = record
        }

        settings["statusLine"] = [
            "type": "command",
            "command": "python3 \"\(bridgePath)\""
        ]
        guard writeSettings(settings, replacing: original) else {
            if let createdRestoration { discardUnusedRestoration(createdRestoration) }
            return Outcome(status: .init(state: .error("write failed"), previousCommand: previous),
                           message: "Failed to write ~/.claude/settings.json.")
        }

        let state: ClaudeBridgeStatus.State = previous == nil ? .installed : .wrapping
        let msg = previous == nil
            ? "Installed ReserveGauge bridge as the Claude status line."
            : "Installed ReserveGauge bridge wrapping your existing status line."
        return Outcome(status: .init(state: state, previousCommand: previous), message: msg)
    }

    // MARK: - Repair

    static func repair() -> Outcome {
        // Install performs validation and backup before redeploying the script.
        return install()
    }

    // MARK: - Uninstall

    static func uninstall() -> Outcome {
        guard SourceDistribution.allowsBundledIntegrations else {
            return failure("Provider configuration is disabled in local source builds.")
        }
        let original: Data?
        do { original = try ActivityConfigFile.read(ClaudePaths.settingsURL) }
        catch { return failure("Claude settings could not be read. No settings were changed.") }
        guard var settings = original.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) else {
            if original != nil {
                return failure("Claude settings could not be read. No settings were changed.")
            }
            return Outcome(status: .init(state: .notInstalled, previousCommand: nil),
                           message: "No Claude settings found; nothing to uninstall.")
        }
        guard let current = settings["statusLine"] as? [String: Any],
              let command = current["command"] as? String, command.contains(marker) else {
            return Outcome(status: currentStatus(), message: "The ReserveGauge bridge is not the active status line. Your settings and restoration record were left untouched.")
        }
        let previous = readPreviousStatusLine()
        if FileManager.default.fileExists(atPath: prevCommandURL.path), previous == nil {
            return failure("The saved status-line restoration record is unreadable. No settings were changed.")
        }
        if let previous {
            settings["statusLine"] = previous
        } else {
            settings.removeValue(forKey: "statusLine")
        }
        guard writeSettings(settings, replacing: original) else {
            return failure("Failed to restore Claude settings. The saved restoration record was retained.")
        }
        // Remove the recovery record only after the settings write succeeds.
        if previous != nil { try? FileManager.default.removeItem(at: prevCommandURL) }
        return Outcome(status: .init(state: .notInstalled, previousCommand: nil),
                       message: previous == nil ? "Removed the ReserveGauge status line."
                           : "Removed bridge and restored your previous status line.")
    }

    // MARK: - Helpers

    /// Copy the bundled python bridge into Application Support and chmod +x.
    private static func deployBridgeScript() -> String? {
        let dest = ClaudePaths.installedBridgeURL
        let name = "reservegauge-claude-statusline-bridge"
        // Bundle.main works in the distributed .app (script lives in
        // Contents/Resources); Bundle.module is the fallback for `swift run`.
        guard let src = Bundle.main.url(forResource: name, withExtension: "py")
            ?? Bundle.module.url(forResource: name, withExtension: "py") else {
            return nil
        }
        do {
            // A failed read/copy must not first delete a working installed bridge.
            try Data(contentsOf: src).write(to: dest, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
            return dest.path
        } catch {
            AppLogger.shared.error("Bridge deploy failed: \(error.localizedDescription)")
            return nil
        }
    }

    private static func readSettings() -> [String: Any]? {
        guard let data = try? Data(contentsOf: ClaudePaths.settingsURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    /// Commit only if the exact settings read at the start are still current.
    /// Internal so synthetic fixtures can exercise a competing writer deterministically.
    @discardableResult
    static func writeSettings(_ settings: [String: Any], replacing original: Data?) -> Bool {
        do {
            let url = ClaudePaths.settingsURL
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
            guard try ActivityConfigFile.read(url) == original else { return false }
            if let original {
                let backup = url.appendingPathExtension("reservegauge-backup")
                if try ActivityConfigFile.read(backup) == nil {
                    try original.write(to: backup, options: .withoutOverwriting)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                }
            }
            try FileManager.default.createDirectory(at: ClaudePaths.claudeDir, withIntermediateDirectories: true)
            // Backup work can take time; recheck before the final atomic replacement.
            guard try ActivityConfigFile.read(url) == original else { return false }
            try data.write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    // Roll back only the record created by this failed install, and only while
    // unchanged and unused. Repairs never pass an existing record to this method.
    static func discardUnusedRestoration(_ created: Data) {
        guard (try? Data(contentsOf: prevCommandURL)) == created else { return }
        if let current = readSettings()?["statusLine"] as? [String: Any],
           (current["command"] as? String)?.contains(marker) == true { return }
        try? FileManager.default.removeItem(at: prevCommandURL)
    }

    private static func writePreviousStatusLine(_ statusLine: [String: Any]) -> Data? {
        // Keep `command` for older bridges; retain every field for exact restoration.
        let obj: [String: Any] = ["command": statusLine["command"]!, "statusLine": statusLine]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        // Do not replace a record created by another operation after validation.
        guard (try? data.write(to: prevCommandURL, options: .withoutOverwriting)) != nil else { return nil }
        return data
    }

    private static func readPreviousCommand() -> String? {
        readPreviousStatusLine()?["command"] as? String
    }

    private static func readPreviousStatusLine() -> [String: Any]? {
        guard let data = try? Data(contentsOf: prevCommandURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let original = obj["statusLine"] as? [String: Any], original["command"] is String {
            return original
        }
        guard obj["statusLine"] == nil, let command = obj["command"] as? String else { return nil }
        return ["type": "command", "command": command] // legacy command-only records
    }

    private static func failure(_ message: String) -> Outcome {
        Outcome(status: .init(state: .error(message), previousCommand: readPreviousCommand()), message: message)
    }
}

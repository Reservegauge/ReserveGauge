import Foundation

/// Installs/uninstalls Claude Code hooks that record activity for the menu-bar
/// orb, including the start and stop of Claude Code subagents.
///
/// Safety guarantees:
///  - only ever touches the `hooks` key (never statusLine or anything else);
///  - merges into any existing hooks arrays non-destructively;
///  - tags our entries with a marker so uninstall removes only ours;
///  - backs up settings.json before any change.
enum ClaudeActivityHookInstaller {

    /// Marker embedded in our hook command so we can find/remove only our entries.
    private static let marker = "reservegauge-activity"

    private static let turnEvents: [(event: String, state: String)] = [
        ("UserPromptSubmit", "working"),
        ("Stop", "done"),
    ]
    private static let subagentEvents: [(event: String, state: String)] = [
        ("SubagentStart", "subagent-working"),
        ("SubagentStop", "subagent-done"),
        ("SessionEnd", "session-ended"),
    ]

    /// Where ReserveGauge keeps its copy of the activity script for installation.
    static var installedScriptURL: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("reservegauge-activity.py")
    }

    // MARK: - Status

    static func isInstalled() -> Bool {
        installed(at: ClaudePaths.settingsURL, tool: "claude", events: turnEvents)
    }

    static func subagentsInstalled(tool: String, at url: URL) -> Bool {
        installed(at: url, tool: tool, events: subagentEvents)
    }

    static var claudeSubagentsInstalled: Bool {
        subagentsInstalled(tool: "claude", at: ClaudePaths.settingsURL)
    }

    static func currentStatus() -> String {
        isInstalled() ? "Installed" : "Not installed"
    }

    @discardableResult
    static func install() -> Bool {
        LocalFileStore.ensureDirectories()
        return deployScript() && edit(at: ClaudePaths.settingsURL, tool: "claude",
                                      events: turnEvents + subagentEvents, installing: true)
    }

    @discardableResult
    static func uninstall() -> Bool {
        edit(at: ClaudePaths.settingsURL, tool: "claude",
             events: turnEvents + subagentEvents, installing: false)
    }

    static func configureCodexSubagents(at url: URL, installing: Bool) -> Bool {
        guard !installing || deployScript() else { return false }
        return edit(at: url, tool: "codex", events: subagentEvents, installing: installing)
    }

    private static func command(_ state: String, tool: String) -> String {
        "python3 \"\(installedScriptURL.path)\" \(tool) \(state)  # \(marker)"
    }

    private static func installed(at url: URL, tool: String,
                                  events: [(event: String, state: String)]) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = obj["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { ours(in: hooks[$0.event], command: command($0.state, tool: tool)) }
    }

    private static func ours(in value: Any?, command: String) -> Bool {
        guard let entries = value as? [[String: Any]] else { return false }
        return entries.contains {
            ($0["hooks"] as? [[String: Any]])?.contains {
                $0["type"] as? String == "command" && $0["command"] as? String == command
            } == true
        }
    }

    // Match only the exact command template we shipped, including the support
    // directory, filename and marker. A foreign command can mention the marker.
    private static func isLegacy(_ entry: [String: Any], state: String, tool: String) -> Bool {
        guard entry["type"] as? String == "command", let value = entry["command"] as? String,
              value != command(state, tool: tool) else { return false }
        let prefix = "python3 \"/"
        let suffix = "/Library/Application Support/ReserveGauge/reservegauge-activity.py\" \(tool) \(state)  # \(marker)"
        guard value.hasPrefix(prefix), value.hasSuffix(suffix), value.count >= prefix.count + suffix.count else { return false }
        let home = value.dropFirst(prefix.count).dropLast(suffix.count)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " /-._"))
        return !home.isEmpty && home.unicodeScalars.allSatisfy(allowed.contains)
    }

    private static func edit(at url: URL, tool: String, events: [(event: String, state: String)],
                             installing: Bool) -> Bool {
        do {
            let original = try ActivityConfigFile.read(url)
            var settings: [String: Any] = [:]
            if let original {
                guard let obj = try JSONSerialization.jsonObject(with: original) as? [String: Any] else { return false }
                settings = obj
            }
            guard settings["hooks"] == nil || settings["hooks"] is [String: Any] else { return false }
            var hooks = settings["hooks"] as? [String: Any] ?? [:]
            var changed = false
            for (event, state) in events {
                let ownCommand = command(state, tool: tool)
                guard hooks[event] == nil || hooks[event] is [[String: Any]] else { return false }
                var groups = hooks[event] as? [[String: Any]] ?? []
                guard groups.allSatisfy({ $0["hooks"] is [[String: Any]] }) else { return false }
                var removed = false
                groups = groups.compactMap { group in
                    let entries = group["hooks"] as! [[String: Any]]
                    let retained = entries.filter { entry in
                        !isLegacy(entry, state: state, tool: tool)
                            && (installing || entry["type"] as? String != "command" || entry["command"] as? String != ownCommand)
                    }
                    guard retained.count != entries.count else { return group }
                    removed = true
                    guard !retained.isEmpty else { return nil }
                    var copy = group
                    copy["hooks"] = retained
                    return copy
                }
                if installing && !ours(in: groups, command: ownCommand) {
                    groups.append(["hooks": [["type": "command", "command": ownCommand]]])
                } else if !removed { continue }
                if groups.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = groups }
                changed = true
            }
            guard changed else { return true }
            if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
            try ActivityConfigFile.write(data, to: url, replacing: original)
            return true
        } catch { return false }
    }

    /// Replace the bundled hook script atomically while other sessions may call it.
    private static func deployScript() -> Bool {
        let name = "reservegauge-activity"
        guard let src = Bundle.main.url(forResource: name, withExtension: "py")
            ?? Bundle.module.url(forResource: name, withExtension: "py") else { return false }
        do {
            try Data(contentsOf: src).write(to: installedScriptURL, options: .atomic)
            return true
        } catch {
            AppLogger.shared.error("Activity script deploy failed: \(error.localizedDescription)")
            return false
        }
    }

}

// Shared by both activity installers. Missing is the only safe empty-file case.
enum ActivityConfigFile {
    static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    static func write(_ data: Data, to url: URL, replacing original: Data?) throws {
        guard try read(url) == original else { throw CocoaError(.fileWriteUnknown) }
        if original != nil {
            let backup = url.appendingPathExtension("reservegauge-activity-backup")
            if try read(backup) == nil {
                try FileManager.default.copyItem(at: url, to: backup)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

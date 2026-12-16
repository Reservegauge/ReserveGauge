import Foundation

/// Installs/uninstalls a Codex `notify` wrapper that records activity for the
/// menu-bar orb. Codex exposes a single `notify = [...]` slot, so we wrap it:
/// our helper writes the Codex "done" record, then forwards to whatever notify
/// program was configured before (e.g. a Computer Use client).
///
/// Safety guarantees:
///  - in config.toml, only touches the top-level `notify =` line;
///  - merges ReserveGauge subagent hooks into hooks.json;
///  - persists the previous notify array to a sidecar so uninstall restores it;
///  - backs up config.toml before any change.
enum CodexActivityHookInstaller {

    /// Where ReserveGauge keeps its copy of the notify wrapper for installation.
    static var installedScriptURL: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("reservegauge-codex-notify.py")
    }

    /// Sidecar storing the previous `notify` argv so the wrapper (and uninstall)
    /// can restore it exactly.
    static var prevNotifyURL: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("codex-prev-notify.json")
    }

    private static var configURL: URL { CodexConfigReader.configURL }

    private static var hooksURL: URL { configURL.deletingLastPathComponent().appendingPathComponent("hooks.json") }

    static var subagentsInstalled: Bool {
        ClaudeActivityHookInstaller.subagentsInstalled(tool: "codex", at: hooksURL)
    }

    static func configureSubagents(installing: Bool) -> Bool {
        if installing { LocalFileStore.ensureDirectories() }
        return ClaudeActivityHookInstaller.configureCodexSubagents(at: hooksURL, installing: installing)
    }

    private struct Previous: Codable {
        let argv: [String]
        let field: String?
    }

    private struct Field {
        let range: Range<Int>
        let previous: Previous
    }

    static func isInstalled() -> Bool { currentNotifyArgv() == [installedScriptURL.path] }

    static func currentNotifyArgv() -> [String]? {
        guard let data = try? ActivityConfigFile.read(configURL),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return (try? field(in: text.components(separatedBy: "\n")))?.previous.argv
    }

    @discardableResult
    static func install() -> Bool { edit(installing: true) }

    @discardableResult
    static func uninstall() -> Bool { edit(installing: false) }

    private static func edit(installing: Bool) -> Bool {
        do {
            let original = try ActivityConfigFile.read(configURL)
            guard let text = String(data: original ?? Data(), encoding: .utf8) else { return false }
            var lines = text.components(separatedBy: "\n")
            let current = try field(in: lines)
            let owned = current?.previous.argv == [installedScriptURL.path]
            if installing {
                // A moved wrapper or python invocation can share our sidecar.
                // Never record it as its own previous command.
                if !owned, current?.previous.argv.contains(where: {
                    URL(fileURLWithPath: $0).lastPathComponent == installedScriptURL.lastPathComponent
                }) == true { return false }
                LocalFileStore.ensureDirectories()
                guard deployScript() != nil else { return false }
                guard !owned else { return true }
                let prev = current?.previous ?? Previous(argv: [], field: nil)
                try JSONEncoder().encode(prev).write(to: prevNotifyURL, options: .atomic)
                let line = "notify = [\(tomlString(installedScriptURL.path))]"
                lines.replaceSubrange(current?.range ?? 0..<0, with: [line])
            } else {
                guard owned, let current else { return true }
                let saved = try ActivityConfigFile.read(prevNotifyURL)
                let prev = try saved.map { try JSONDecoder().decode(Previous.self, from: $0) }
                let restore: [String]
                if let raw = prev?.field {
                    let restored = raw.components(separatedBy: "\n")
                    guard let parsed = try field(in: restored), parsed.range == restored.indices,
                          parsed.previous.argv == prev?.argv else { return false }
                    restore = restored
                } else if let argv = prev?.argv, !argv.isEmpty {
                    restore = ["notify = [\(argv.map(tomlString).joined(separator: ", "))]"]
                } else { restore = [] }
                lines.replaceSubrange(current.range, with: restore)
            }
            try ActivityConfigFile.write(Data(lines.joined(separator: "\n").utf8), to: configURL, replacing: original)
            if !installing { try? FileManager.default.removeItem(at: prevNotifyURL) }
            return true
        } catch { return false }
    }

    // Recognise exactly a top-level string array. Decline ambiguous top-level
    // constructs rather than treating the contents of a multiline value as keys.
    private static func field(in lines: [String]) throws -> Field? {
        let invalid = CocoaError(.fileReadCorruptFile)
        var found: Field?
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { i += 1; continue }
            if line.hasPrefix("[") { break }
            guard let eq = line.firstIndex(of: "=") else { throw invalid }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if ["notify", "\"notify\"", "'notify'"].contains(key) {
                guard found == nil else { throw invalid }
                let start = i
                var body = String(line[line.index(after: eq)...])
                while true {
                    if let argv = try parseArray(body) {
                        found = Field(range: start..<(i+1), previous: Previous(argv: argv, field: lines[start...i].joined(separator: "\n")))
                        break
                    }
                    i += 1
                    guard i < lines.count else { throw invalid }
                    body += "\n" + lines[i]
                }
            } else {
                let rhs = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                guard !key.contains("\\"), !key.hasPrefix("notify."), !rhs.contains("\"\"\""), !rhs.contains("'''"),
                      !rhs.hasPrefix("[") || rhs.hasSuffix("]") else { throw invalid }
            }
            i += 1
        }
        return found
    }

    // nil means the valid prefix needs another physical line.
    private static func parseArray(_ text: String) throws -> [String]? {
        let scanner = Scanner(string: text)
        scanner.charactersToBeSkipped = nil
        let invalid = CocoaError(.fileReadCorruptFile)
        func whitespace() {
            while true {
                _ = scanner.scanCharacters(from: .whitespacesAndNewlines)
                guard scanner.scanString("#") != nil else { return }
                _ = scanner.scanUpToCharacters(from: .newlines)
            }
        }
        whitespace()
        guard scanner.scanString("[") != nil else { throw invalid }
        var argv: [String] = []
        var needsComma = false
        while true {
            whitespace()
            if scanner.isAtEnd { return nil }
            if scanner.scanString("]") != nil {
                whitespace()
                guard scanner.isAtEnd else { throw invalid }
                return argv
            }
            if needsComma {
                guard scanner.scanString(",") != nil else { throw invalid }
                needsComma = false
                continue
            }
            let start = scanner.currentIndex
            guard let quote = scanner.scanCharacter(), quote == "\"" || quote == "'" else { throw invalid }
            while true {
                guard let ch = scanner.scanCharacter(), !ch.isNewline else { throw invalid }
                if ch == quote { break }
                if ch == "\\", quote == "\"" { guard scanner.scanCharacter() != nil else { throw invalid } }
            }
            let raw = text[start..<scanner.currentIndex]
            if quote == "'" { argv.append(String(raw.dropFirst().dropLast())) }
            else { argv.append(try JSONDecoder().decode(String.self, from: Data(raw.utf8))) }
            needsComma = true
        }
    }

    /// Encode a string as a double-quoted TOML basic string.
    private static func tomlString(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func deployScript() -> String? {
        let dest = installedScriptURL
        let name = "reservegauge-codex-notify"
        guard let src = Bundle.main.url(forResource: name, withExtension: "py")
            ?? Bundle.module.url(forResource: name, withExtension: "py") else {
            return nil
        }
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: src, to: dest)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
            return dest.path
        } catch {
            AppLogger.shared.error("Codex notify deploy failed: \(error.localizedDescription)")
            return nil
        }
    }

}

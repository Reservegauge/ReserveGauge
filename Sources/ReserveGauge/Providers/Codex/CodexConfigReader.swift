import Foundation

/// Reads ~/.codex/config.toml for display/scenario hints. Best-effort, never required.
struct CodexConfig {
    var model: String?
    var modelReasoningEffort: String?
    var planModeReasoningEffort: String?
    var serviceTier: String?
    var fastMode: String?

    func resolvedSpeedMode(model: String?, serviceTier override: String? = nil) -> String? {
        let tier = (override ?? serviceTier)?.lowercased()
        if tier == "default" || tier == "standard" { return "standard" }
        if let tier {
            guard tier == "fast" || tier == "priority" else { return nil }
        } else {
            switch fastMode?.lowercased() {
            case "false", "standard": return "standard"
            case "true", "fast", "fast-gpt-5.5", "fast-gpt-5.4", "unknown-fast": break
            default: return nil
            }
        }
        if model?.hasPrefix("gpt-5.5") == true { return "fast-gpt-5.5" }
        if model?.hasPrefix("gpt-5.4") == true { return "fast-gpt-5.4" }
        return "unknown-fast"
    }
}

enum CodexConfigReader {
    static var configURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/config.toml")
    }

    static func read() -> CodexConfig {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            return CodexConfig()
        }
        return parse(text)
    }

    static func parse(_ text: String) -> CodexConfig {
        var values: [String: String] = [:]
        var seen = Set<String>()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            // TOML assignments after a table header belong to that table, never root.
            if trimmed.hasPrefix("[") { break }
            guard let equal = trimmed.firstIndex(of: "=") else { break }
            let key = String(trimmed[..<equal]).trimmingCharacters(in: .whitespaces)
            let raw = String(trimmed[trimmed.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            // Do not mistake contents of unsupported multiline values for root keys.
            guard let value = singleLineValue(raw) else { break }
            guard seen.insert(key).inserted else { values[key] = nil; continue }
            values[key] = scalar(value)
        }
        return CodexConfig(model: values["model"], modelReasoningEffort: values["model_reasoning_effort"],
                           planModeReasoningEffort: values["plan_mode_reasoning_effort"],
                           serviceTier: values["service_tier"], fastMode: values["fast"] ?? values["fast_mode"])
    }

    /// Strip only comments outside strings. Balanced single-line collections can
    /// be skipped; multiline/ambiguous syntax ends this best-effort root scan.
    private static func singleLineValue(_ raw: String) -> String? {
        var quote: Character?, escaped = false, depth = 0
        var end = raw.endIndex
        for index in raw.indices {
            let c = raw[index]
            if let q = quote {
                if escaped { escaped = false }
                else if q == "\"" && c == "\\" { escaped = true }
                else if c == q { quote = nil }
            } else if c == "#" { end = index; break }
            else if c == "\"" || c == "'" {
                if raw[index...].hasPrefix(String(repeating: String(c), count: 3)) { return nil }
                quote = c
            }
            else if c == "[" || c == "{" { depth += 1 }
            else if c == "]" || c == "}" { depth -= 1 }
            if depth < 0 { return nil }
        }
        guard quote == nil, depth == 0 else { return nil }
        return String(raw[..<end]).trimmingCharacters(in: .whitespaces)
    }

    private static func scalar(_ value: String) -> String? {
        if value == "true" || value == "false" { return value }
        if value.hasPrefix("\""), let data = value.data(using: .utf8) {
            // JSON's basic string escapes are a conservative TOML subset.
            return try? JSONDecoder().decode(String.self, from: data)
        }
        if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
            let literal = String(value.dropFirst().dropLast())
            return literal.contains("'") ? nil : literal
        }
        return nil
    }
}

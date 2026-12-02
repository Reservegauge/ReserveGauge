import Foundation

/// Helpers for newline-delimited JSON (NDJSON) encode/decode.
enum JSONLines {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        // Flexible ISO-8601 parsing so snapshots written by the Python bridge
        // (which may carry fractional seconds) decode alongside Swift-written
        // ones. Falls back to epoch seconds.
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let raw = try? container.decode(String.self), let date = parseDate(raw) {
                return date
            }
            if let epoch = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: epoch > 5_000_000_000 ? epoch / 1000 : epoch)
            }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unrecognised date"))
        }
        return d
    }()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Parse an ISO-8601 string (with or without fractional seconds) or epoch.
    /// Fast path handles the overwhelmingly common UTC form ("…Z") without an
    /// ISO8601DateFormatter, which is heavyweight and was the app's hottest
    /// function (it ran per line on every store decode and transcript scan).
    static func parseDate(_ raw: String) -> Date? {
        if let d = fastUTCISO8601(raw) { return d }
        if let d = isoFractional.date(from: raw) { return d }
        if let d = isoPlain.date(from: raw) { return d }
        if let epoch = Double(raw) {
            return Date(timeIntervalSince1970: epoch > 5_000_000_000 ? epoch / 1000 : epoch)
        }
        return nil
    }

    /// Zero-formatter parse of "YYYY-MM-DDTHH:MM:SS(.fff…)?Z" (UTC). Returns nil
    /// for any other shape (e.g. a numeric offset) so the caller falls back.
    private static func fastUTCISO8601(_ raw: String) -> Date? {
        let b = Array(raw.utf8)
        guard b.count >= 20 else { return nil }
        func digit(_ i: Int) -> Int? { let c = b[i]; return (48...57).contains(c) ? Int(c - 48) : nil }
        func num(_ start: Int, _ len: Int) -> Int? {
            var v = 0
            for i in start..<(start + len) { guard let d = digit(i) else { return nil }; v = v * 10 + d }
            return v
        }
        guard b[4] == 45, b[7] == 45, b[10] == 84 || b[10] == 116,   // "-", "-", "T"/"t"
              b[13] == 58, b[16] == 58,                               // ":", ":"
              let yr = num(0, 4), let mo = num(5, 2), let dy = num(8, 2),
              let hh = num(11, 2), let mi = num(14, 2), let ss = num(17, 2) else { return nil }
        var idx = 19, frac = 0.0
        if idx < b.count, b[idx] == 46 {                              // "."
            idx += 1; var scale = 0.1
            while idx < b.count, let d = digit(idx) { frac += Double(d) * scale; scale *= 0.1; idx += 1 }
        }
        guard idx == b.count - 1, b[idx] == 90 || b[idx] == 122 else { return nil }  // trailing "Z"/"z"
        // Days since 1970-01-01 (Howard Hinnant's civil-from-days algorithm).
        let y = mo <= 2 ? yr - 1 : yr
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + dy - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Date(timeIntervalSince1970: Double(days * 86_400 + hh * 3_600 + mi * 60 + ss) + frac)
    }

    /// Encode a single value to one JSON line (no embedded newlines).
    static func encodeLine<T: Encodable>(_ value: T) throws -> String {
        let data = try encoder.encode(value)
        let str = String(decoding: data, as: UTF8.self)
        return str.replacingOccurrences(of: "\n", with: " ")
    }

    /// Decode all valid lines, skipping malformed ones.
    static func decodeLines<T: Decodable>(_ type: T.Type, from text: String) -> [T] {
        var results: [T] = []
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
            if let value = try? decoder.decode(T.self, from: data) {
                results.append(value)
            }
        }
        return results
    }
}

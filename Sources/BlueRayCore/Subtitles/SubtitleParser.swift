import Foundation

public enum SubtitleParser {
    /// Reads a subtitle file with automatic encoding detection (UTF-8, UTF-16, EUC-KR / CP949 fallback for Korean files).
    public static func loadCues(from url: URL) throws -> [SubtitleCue] {
        let data = try Data(contentsOf: url)
        let content = decodeText(data: data)
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "ass", "ssa":
            return parseASS(content)
        case "vtt":
            return parseWebVTT(content)
        case "smi", "sami":
            return parseSAMI(content)
        default:
            return parseSRT(content)
        }
    }

    public static func decodeText(data: Data) -> String {
        // Strip UTF-8 BOM if present
        if data.starts(with: [0xEF, 0xBB, 0xBF]),
           let str = String(data: data.dropFirst(3), encoding: .utf8) {
            return str
        }
        if let str = String(data: data, encoding: .utf8) {
            return str
        }
        if let str = String(data: data, encoding: .utf16) {
            return str
        }
        // EUC-KR / CP949 (Windows Korean code page 949)
        let cp949 = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.dosKorean.rawValue)
        )
        if let str = String(data: data, encoding: String.Encoding(rawValue: cp949)) {
            return str
        }
        let eucKR = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)
        )
        if let str = String(data: data, encoding: String.Encoding(rawValue: eucKR)) {
            return str
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - SRT

    public static func parseSRT(_ content: String) -> [SubtitleCue] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        cues.reserveCapacity(blocks.count)

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            guard !lines.isEmpty else { continue }
            guard let timeLineIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeParts = lines[timeLineIdx].components(separatedBy: "-->")
            guard timeParts.count == 2,
                  let start = parseTimestamp(timeParts[0]),
                  let end = parseTimestamp(timeParts[1]) else {
                continue
            }

            let rawText = lines[(timeLineIdx + 1)...].joined(separator: "\n")
            let cleaned = stripFormattingTags(rawText)
            guard !cleaned.isEmpty else { continue }

            cues.append(SubtitleCue(
                startTime: start,
                endTime: max(end, start + 0.5),
                originalText: cleaned
            ))
        }

        return cues.sorted { $0.startTime < $1.startTime }
    }

    // MARK: - WebVTT

    public static func parseWebVTT(_ content: String) -> [SubtitleCue] {
        var stripped = content.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if stripped.hasPrefix("WEBVTT") {
            if let range = stripped.range(of: "\n\n") {
                stripped = String(stripped[range.upperBound...])
            }
        }
        return parseSRT(stripped)
    }

    // MARK: - ASS / SSA

    public static func parseASS(_ content: String) -> [SubtitleCue] {
        let lines = content.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var cues: [SubtitleCue] = []

        for line in lines {
            guard line.hasPrefix("Dialogue:") else { continue }
            let body = line.dropFirst("Dialogue:".count)
            // Split into at most 10 comma-separated fields
            var fields: [String] = []
            var current = ""
            for ch in body {
                if ch == "," && fields.count < 9 {
                    fields.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                } else {
                    current.append(ch)
                }
            }
            fields.append(current)
            guard fields.count >= 10,
                  let start = parseASSTimestamp(fields[1]),
                  let end = parseASSTimestamp(fields[2]) else {
                continue
            }
            let text = stripFormattingTags(fields[9])
            guard !text.isEmpty else { continue }
            cues.append(SubtitleCue(startTime: start, endTime: max(end, start + 0.5), originalText: text))
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    // MARK: - SAMI (.smi)

    public static func parseSAMI(_ content: String) -> [SubtitleCue] {
        let pattern = #"(?is)<SYNC\s+Start\s*=\s*["']?(\d+)["']?\s*[^>]*>(.*?)(?=<SYNC\s+Start\s*=|</BODY>|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: ns.length))

        var rawEntries: [(TimeInterval, String)] = []
        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let msStr = ns.substring(with: m.range(at: 1))
            guard let ms = Double(msStr) else { continue }
            let body = ns.substring(with: m.range(at: 2))
                .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ", options: .caseInsensitive)
            let cleaned = stripFormattingTags(body)
            rawEntries.append((ms / 1000.0, cleaned))
        }

        var cues: [SubtitleCue] = []
        for i in 0..<rawEntries.count {
            let (start, text) = rawEntries[i]
            guard !text.isEmpty else { continue }
            let end = (i + 1 < rawEntries.count)
                ? min(rawEntries[i + 1].0, start + 8.0)
                : start + 4.0
            cues.append(SubtitleCue(startTime: start, endTime: max(end, start + 0.5), originalText: text))
        }
        return cues
    }

    // MARK: - Serialization

    public static func serializeSRT(_ cues: [SubtitleCue], preferTranslated: Bool = true, bilingual: Bool = false) -> String {
        var lines: [String] = []
        lines.reserveCapacity(cues.count * 4)

        for (index, cue) in cues.enumerated() {
            let text: String
            if bilingual, let ko = cue.translatedText, !ko.isEmpty, ko != cue.originalText {
                text = "\(ko)\n\(cue.originalText)"
            } else if preferTranslated, let ko = cue.translatedText, !ko.isEmpty {
                text = ko
            } else {
                text = cue.originalText
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            lines.append("\(index + 1)")
            lines.append("\(formatSRTTimestamp(cue.startTime)) --> \(formatSRTTimestamp(cue.endTime))")
            lines.append(trimmed)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Saves bilingual cue cache as JSON so both original English and Korean translations persist accurately.
    public static func saveCueCacheJSON(_ cues: [SubtitleCue], to url: URL) throws {
        let data = try JSONEncoder().encode(cues)
        try data.write(to: url, options: .atomic)
    }

    public static func loadCueCacheJSON(from url: URL) throws -> [SubtitleCue] {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([SubtitleCue].self, from: data)
    }

    // MARK: - Helpers

    public static func stripFormattingTags(_ text: String) -> String {
        var s = text
        // Convert ASS line breaks
        s = s.replacingOccurrences(of: "\\N", with: "\n")
        s = s.replacingOccurrences(of: "\\n", with: "\n")
        s = s.replacingOccurrences(of: "\\h", with: " ")
        // Strip ASS override blocks {\...}
        s = s.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        // Strip HTML/XML tags
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        // Decode common HTML entities
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        s = s.replacingOccurrences(of: "&lt;", with: "<")
        s = s.replacingOccurrences(of: "&gt;", with: ">")
        s = s.replacingOccurrences(of: "&quot;", with: "\"")
        s = s.replacingOccurrences(of: "&#39;", with: "'")
        s = s.replacingOccurrences(of: "&apos;", with: "'")

        let cleanedLines = s
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return cleanedLines.joined(separator: "\n")
    }

    public static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
            .first
            .map(String.init) ?? ""
        let normalized = token.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":").map(String.init)
        if parts.count == 3,
           let h = Double(parts[0]),
           let m = Double(parts[1]),
           let s = Double(parts[2]) {
            return h * 3600.0 + m * 60.0 + s
        } else if parts.count == 2,
                  let m = Double(parts[0]),
                  let s = Double(parts[1]) {
            return m * 60.0 + s
        }
        return nil
    }

    private static func parseASSTimestamp(_ raw: String) -> TimeInterval? {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: ":").map(String.init)
        guard parts.count == 3,
              let h = Double(parts[0]),
              let m = Double(parts[1]),
              let s = Double(parts[2]) else { return nil }
        return h * 3600.0 + m * 60.0 + s
    }

    public static func formatSRTTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0.0, seconds)
        let totalMs = Int((clamped * 1000.0).rounded())
        let h = totalMs / 3_600_000
        let m = (totalMs % 3_600_000) / 60_000
        let s = (totalMs % 60_000) / 1000
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    public static func containsKorean(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0xAC00...0xD7A3).contains(scalar.value) || (0x3131...0x318E).contains(scalar.value)
        }
    }
}

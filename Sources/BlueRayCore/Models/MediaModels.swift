import Foundation

public enum MediaSource: Equatable, Hashable, Codable, Sendable {
    case bluray(path: String, titleIndex: Int)
    case file(path: String)

    public var path: String {
        switch self {
        case .bluray(let path, _), .file(let path):
            return path
        }
    }

    public var displayName: String {
        let url = URL(fileURLWithPath: path)
        if case .bluray(_, let idx) = self {
            let base = url.lastPathComponent
            return "\(base) (타이틀 \(idx + 1))"
        }
        return url.deletingPathExtension().lastPathComponent
    }

    public var isBluray: Bool {
        if case .bluray = self { return true }
        return false
    }
}

public struct BlurayDiscSummary: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let discName: String
    public let volumeID: String
    public let aacsDetected: Bool
    public let aacsHandled: Bool
    public let aacsErrorCode: Int
    public let bdplusDetected: Bool
    public let bdplusHandled: Bool
    public let topMenuSupported: Bool
    public let bdjDetected: Bool
    public let mainTitleIndex: Int
    public let titles: [BlurayTitleSummary]

    public var effectiveName: String {
        if !discName.isEmpty { return discName }
        if !volumeID.isEmpty { return volumeID }
        return URL(fileURLWithPath: path).lastPathComponent
    }
}

public struct BlurayTitleSummary: Identifiable, Equatable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let playlist: UInt32
    public let duration: TimeInterval
    public let chapterCount: Int
    public let audioStreamCount: Int
    public let pgStreamCount: Int
    public let primaryAudioLanguage: String
    public let audioLanguages: [String]
    public let subtitleLanguages: [String]
    public let chapters: [ChapterMark]

    public var formattedDuration: String {
        MediaTimeFormatter.format(duration)
    }
}

public struct ChapterMark: Identifiable, Equatable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let startTime: TimeInterval
    public let duration: TimeInterval

    public var title: String {
        "챕터 \(index + 1)"
    }
}

public enum MediaStreamKind: String, Codable, Sendable {
    case video
    case audio
    case subtitleText
    case subtitleBitmap
}

public struct MediaStreamInfo: Identifiable, Equatable, Sendable {
    public var id: Int { streamIndex }
    public let streamIndex: Int
    public let pid: Int
    public let kind: MediaStreamKind
    public let language: String
    public let title: String
    public let codecName: String
    public let width: Int
    public let height: Int
    public let channels: Int
    public let sampleRate: Int
    public let isDefault: Bool
    public let isForced: Bool

    public var isKorean: Bool {
        let lower = language.lowercased()
        return lower == "kor" || lower == "ko" || lower.hasPrefix("kor") || title.lowercased().contains("korean") || title.contains("한국어") || title.contains("한글")
    }

    public var isEnglish: Bool {
        let lower = language.lowercased()
        return lower == "eng" || lower == "en" || lower.hasPrefix("eng") || title.lowercased().contains("english")
    }

    public var languageDisplayName: String {
        let lower = language.lowercased()
        switch lower {
        case "kor", "ko": return "한국어"
        case "eng", "en": return "영어"
        case "jpn", "ja": return "일본어"
        case "zho", "chi", "zh": return "중국어"
        case "fra", "fre", "fr": return "프랑스어"
        case "deu", "ger", "de": return "독일어"
        case "spa", "es": return "스페인어"
        case "ita", "it": return "이탈리아어"
        case "und", "": return "언어 미지정"
        default: return language.uppercased()
        }
    }

    public var displayLabel: String {
        var parts: [String] = [languageDisplayName]
        if !title.isEmpty {
            parts.append(title)
        }
        if kind == .audio {
            let ch = channels == 6 ? "5.1ch" : (channels == 8 ? "7.1ch" : (channels == 2 ? "2.0ch" : "\(channels)ch"))
            parts.append("\(codecName.uppercased()) \(ch)")
        } else if kind == .subtitleBitmap {
            parts.append("PGS 이미지")
        } else if kind == .subtitleText {
            parts.append(codecName.uppercased())
        }
        if isForced {
            parts.append("강제")
        }
        return parts.joined(separator: " · ")
    }
}

public struct DetectedOpticalDisc: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let volumeName: String
    public let isISO: Bool
}

public struct PlaybackResumePoint: Codable, Equatable, Sendable {
    public let position: TimeInterval
    public let duration: TimeInterval
    public let updatedAt: Date

    public init(position: TimeInterval, duration: TimeInterval, updatedAt: Date = Date()) {
        self.position = position
        self.duration = duration
        self.updatedAt = updatedAt
    }

    public var formattedPosition: String {
        MediaTimeFormatter.format(position)
    }

    public var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(1.0, max(0.0, position / duration))
    }
}

public struct ResumePrompt: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let source: MediaSource
    public let title: String
    public let position: TimeInterval
    public let duration: TimeInterval

    public init(source: MediaSource, title: String, position: TimeInterval, duration: TimeInterval) {
        self.source = source
        self.title = title
        self.position = position
        self.duration = duration
    }

    public var formattedPosition: String {
        MediaTimeFormatter.format(position)
    }
}

public struct RecentMediaItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let title: String
    public let isBluray: Bool
    public let lastTitleIndex: Int
    public let lastPosition: TimeInterval
    public let lastOpenedAt: Date
}

public enum PlaybackState: Equatable, Sendable {
    case idle
    case loading(String)
    case playing
    case paused
    case ended
    case error(String)

    public var isActive: Bool {
        switch self {
        case .playing, .paused, .ended:
            return true
        default:
            return false
        }
    }
}

public enum BlurayMenuKey: Int32, Sendable {
    case rootMenu = 10
    case popup = 11
    case up = 12
    case down = 13
    case left = 14
    case right = 15
    case enter = 16
}

public enum MediaTimeFormatter {
    public static func format(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

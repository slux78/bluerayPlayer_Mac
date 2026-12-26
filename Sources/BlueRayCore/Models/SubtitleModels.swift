import Foundation
import CoreGraphics

public struct SubtitleCue: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var originalText: String
    public var translatedText: String?

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        originalText: String,
        translatedText: String? = nil
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.originalText = originalText
        self.translatedText = translatedText
    }
}

public struct PGSBitmapOverlay: Equatable, Sendable {
    public let image: CGImage
    public let rect: CGRect       // in canvas coordinates
    public let canvasSize: CGSize
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public static func == (lhs: PGSBitmapOverlay, rhs: PGSBitmapOverlay) -> Bool {
        lhs.startTime == rhs.startTime &&
        lhs.endTime == rhs.endTime &&
        lhs.rect == rhs.rect &&
        lhs.canvasSize == rhs.canvasSize
    }
}

public enum SubtitleTrackSource: Equatable, Sendable {
    case embedded(streamIndex: Int, isBitmap: Bool)
    case externalFile(url: URL)
    case onlineDownloaded(fileID: Int, releaseName: String, cachedURL: URL)
    case translatedCache(sourceDescription: String, cachedURL: URL)
}

public struct SubtitleTrackOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let language: String
    public let isKorean: Bool
    public let isEnglish: Bool
    public let source: SubtitleTrackSource

    public var isBitmapEmbedded: Bool {
        if case .embedded(_, let isBitmap) = source {
            return isBitmap
        }
        return false
    }

    public var streamIndex: Int? {
        if case .embedded(let idx, _) = source {
            return idx
        }
        return nil
    }
}

public enum SubtitleDisplayMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case translatedOnly = "korean_only"
    case bilingual = "bilingual"
    case originalOnly = "original_only"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .translatedOnly: return "한글만 표시"
        case .bilingual: return "한글 + 원문 동시 표시"
        case .originalOnly: return "원문만 표시"
        }
    }
}

public struct LLMModelInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String? = nil) {
        self.id = id
        self.displayName = (displayName?.isEmpty == false) ? displayName! : id
    }

    public var pickerLabel: String {
        if displayName.lowercased() == id.lowercased() {
            return id
        }
        return "\(displayName) (\(id))"
    }
}

public enum TranslationProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case gemini = "gemini"
    case openAI = "openai"
    case appleOnDevice = "apple"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gemini: return "Gemini API (자연스러운 문맥 번역)"
        case .openAI: return "OpenAI / 호환 LLM API"
        case .appleOnDevice: return "Apple 온디바이스 번역 (무료·오프라인)"
        }
    }

    public var shortName: String {
        switch self {
        case .gemini: return "Gemini"
        case .openAI: return "OpenAI"
        case .appleOnDevice: return "Apple 기본"
        }
    }
}

public enum AutoTranslationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case preTranslate = "pre_translate"
    case realTime = "real_time"
    case manual = "manual"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .preTranslate: return "사전 일괄 번역 + 캐시 (가장 자연스러움)"
        case .realTime: return "실시간 번역 (즉시 재생)"
        case .manual: return "수동 번역"
        }
    }
}

public struct OnlineSubtitleResult: Identifiable, Equatable, Sendable {
    public let id: String
    public let fileID: Int
    public let fileName: String
    public let releaseName: String
    public let language: String
    public let downloadCount: Int
    public let rating: Double
    public let fps: Double?
    public let hearingImpaired: Bool
    public let fromTrusted: Bool
    public let movieHashMatch: Bool
    public let uploader: String
}

public struct TranslationJobProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case extractingAndOCR
        case translating
        case completed
        case failed(String)
    }

    public var phase: Phase = .idle
    public var fraction: Double = 0.0
    public var statusMessage: String = ""
    public var extractedCues: Int = 0
    public var translatedCues: Int = 0
    public var totalCues: Int = 0

    public var isRunning: Bool {
        phase == .extractingAndOCR || phase == .translating
    }
}

public struct ActiveSubtitlePresentation: Equatable, Sendable {
    public var koreanText: String?
    public var originalText: String?
    public var bitmapOverlay: PGSBitmapOverlay?
    public var isTranslatingLive: Bool = false

    public var isEmpty: Bool {
        (koreanText == nil || koreanText?.isEmpty == true) &&
        (originalText == nil || originalText?.isEmpty == true) &&
        bitmapOverlay == nil
    }
}

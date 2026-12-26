import Foundation
import Combine

@MainActor
public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    private let defaults: UserDefaults

    // MARK: - Translation Settings
    @Published public var translationProvider: TranslationProvider {
        didSet { defaults.set(translationProvider.rawValue, forKey: Keys.translationProvider) }
    }
    @Published public var autoTranslationMode: AutoTranslationMode {
        didSet { defaults.set(autoTranslationMode.rawValue, forKey: Keys.autoTranslationMode) }
    }
    @Published public var geminiAPIKey: String {
        didSet { defaults.set(geminiAPIKey, forKey: Keys.geminiAPIKey) }
    }
    @Published public var geminiModel: String {
        didSet { defaults.set(geminiModel, forKey: Keys.geminiModel) }
    }
    @Published public var openAIAPIKey: String {
        didSet { defaults.set(openAIAPIKey, forKey: Keys.openAIAPIKey) }
    }
    @Published public var openAIBaseURL: String {
        didSet { defaults.set(openAIBaseURL, forKey: Keys.openAIBaseURL) }
    }
    @Published public var openAIModel: String {
        didSet { defaults.set(openAIModel, forKey: Keys.openAIModel) }
    }
    @Published public var customTranslationStylePrompt: String {
        didSet { defaults.set(customTranslationStylePrompt, forKey: Keys.customTranslationStylePrompt) }
    }

    // MARK: - Online Subtitle Search Settings (OpenSubtitles.com)
    @Published public var openSubtitlesAPIKey: String {
        didSet { defaults.set(openSubtitlesAPIKey, forKey: Keys.openSubtitlesAPIKey) }
    }
    @Published public var openSubtitlesUsername: String {
        didSet { defaults.set(openSubtitlesUsername, forKey: Keys.openSubtitlesUsername) }
    }
    @Published public var openSubtitlesPassword: String {
        didSet { defaults.set(openSubtitlesPassword, forKey: Keys.openSubtitlesPassword) }
    }
    @Published public var autoSearchOnlineSubtitles: Bool {
        didSet { defaults.set(autoSearchOnlineSubtitles, forKey: Keys.autoSearchOnlineSubtitles) }
    }

    // MARK: - Playback & Subtitle Presentation Settings
    @Published public var enableHardwareDecode: Bool {
        didSet { defaults.set(enableHardwareDecode, forKey: Keys.enableHardwareDecode) }
    }
    @Published public var preferredAudioLanguage: String {
        didSet { defaults.set(preferredAudioLanguage, forKey: Keys.preferredAudioLanguage) }
    }
    @Published public var subtitleDisplayMode: SubtitleDisplayMode {
        didSet { defaults.set(subtitleDisplayMode.rawValue, forKey: Keys.subtitleDisplayMode) }
    }
    @Published public var subtitleFontSize: Double {
        didSet { defaults.set(subtitleFontSize, forKey: Keys.subtitleFontSize) }
    }
    @Published public var subtitleBottomMargin: Double {
        didSet { defaults.set(subtitleBottomMargin, forKey: Keys.subtitleBottomMargin) }
    }
    @Published public var subtitleBackgroundOpacity: Double {
        didSet { defaults.set(subtitleBackgroundOpacity, forKey: Keys.subtitleBackgroundOpacity) }
    }
    @Published public var subtitleOffsetSeconds: Double {
        didSet { defaults.set(subtitleOffsetSeconds, forKey: Keys.subtitleOffsetSeconds) }
    }
    @Published public var aacsKeyFilePath: String {
        didSet { defaults.set(aacsKeyFilePath, forKey: Keys.aacsKeyFilePath) }
    }

    // MARK: - Recent History & Resume Progress
    @Published public var recentItems: [RecentMediaItem] {
        didSet {
            if let data = try? JSONEncoder().encode(recentItems) {
                defaults.set(data, forKey: Keys.recentItems)
            }
        }
    }
    @Published public var resumePoints: [String: PlaybackResumePoint] {
        didSet {
            if let data = try? JSONEncoder().encode(resumePoints) {
                defaults.set(data, forKey: Keys.resumePoints)
            }
        }
    }

    // MARK: - Live LLM Model Catalog Cache (Auto-updated on Launch)
    @Published public var cachedGeminiModels: [LLMModelInfo] {
        didSet {
            if let data = try? JSONEncoder().encode(cachedGeminiModels) {
                defaults.set(data, forKey: Keys.cachedGeminiModels)
            }
        }
    }
    @Published public var cachedOpenAIModels: [LLMModelInfo] {
        didSet {
            if let data = try? JSONEncoder().encode(cachedOpenAIModels) {
                defaults.set(data, forKey: Keys.cachedOpenAIModels)
            }
        }
    }
    @Published public var lastModelCatalogSyncDate: Date? {
        didSet {
            if let d = lastModelCatalogSyncDate {
                defaults.set(d.timeIntervalSince1970, forKey: Keys.lastModelCatalogSyncDate)
            } else {
                defaults.removeObject(forKey: Keys.lastModelCatalogSyncDate)
            }
        }
    }
    @Published public var isRefreshingModels: Bool = false
    @Published public var modelSyncStatusMessage: String? = nil

    public nonisolated static let defaultGeminiModels: [LLMModelInfo] = [
        LLMModelInfo(id: "gemini-flash-latest", displayName: "Gemini Flash Latest (항상 최신)"),
        LLMModelInfo(id: "gemini-3.5-flash", displayName: "Gemini 3.5 Flash"),
        LLMModelInfo(id: "gemini-3.5-flash-lite", displayName: "Gemini 3.5 Flash Lite"),
        LLMModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon"),
        LLMModelInfo(id: "gemini-pro-latest", displayName: "Gemini Pro Latest")
    ]

    public nonisolated static let defaultOpenAIModels: [LLMModelInfo] = [
        LLMModelInfo(id: "gpt-4o-mini", displayName: "GPT-4o mini"),
        LLMModelInfo(id: "gpt-4o", displayName: "GPT-4o")
    ]

    public nonisolated static let defaultTranslationPrompt = """
    당신은 전문 영화·드라마 한국어 자막 번역가입니다.
    영어 대사를 한국 시청자가 몰입해서 자연스럽게 읽을 수 있는 구어체 한국어 자막으로 번역하세요.
    규칙:
    1. 직역하지 말고 상황·감정·문맥에 맞는 자연스러운 한국어 표현을 사용하세요.
    2. 이전 대사의 맥락을 참고해 인물 간 반말/존댓말 톤을 일관되게 유지하세요.
    3. 자막은 한눈에 읽히도록 간결하게(보통 1~2줄) 다듬고, 고유명사는 자연스러운 한국어 표기를 따르세요.
    4. 욕설·관용구·유머는 한국어 뉘앙스에 맞게 자연스럽게 의역하세요.
    """

    public static var defaultAACSKeyPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aacs/KEYDB.cfg").path
    }

    public var hasAACSKeyFile: Bool {
        let path = aacsKeyFilePath.isEmpty ? Self.defaultAACSKeyPath : aacsKeyFilePath
        return FileManager.default.fileExists(atPath: path)
    }

    public var resolvedAACSKeyFilePath: String? {
        let path = aacsKeyFilePath.isEmpty ? Self.defaultAACSKeyPath : aacsKeyFilePath
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    public var hasConfiguredLLMKey: Bool {
        switch translationProvider {
        case .gemini:
            return !geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .openAI:
            return !openAIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                   openAIBaseURL.contains("localhost") || openAIBaseURL.contains("127.0.0.1")
        case .appleOnDevice:
            return true
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let envGeminiKey = defaults.string(forKey: Keys.geminiAPIKey)
            ?? ProcessInfo.processInfo.environment["GEMINI_API_KEY"] ?? ""
        let envOpenAIKey = defaults.string(forKey: Keys.openAIAPIKey)
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"] ?? ""

        self.geminiAPIKey = envGeminiKey
        self.geminiModel = defaults.string(forKey: Keys.geminiModel) ?? "gemini-flash-latest"

        self.openAIAPIKey = envOpenAIKey
        self.openAIBaseURL = defaults.string(forKey: Keys.openAIBaseURL) ?? "https://api.openai.com/v1"
        self.openAIModel = defaults.string(forKey: Keys.openAIModel) ?? "gpt-4o-mini"

        // Default to Gemini/OpenAI only if an API key is already present;
        // otherwise default to macOS built-in Apple On-Device Translation so Korean translation works immediately!
        let savedProvider = defaults.string(forKey: Keys.translationProvider).flatMap(TranslationProvider.init)
        if let savedProvider {
            self.translationProvider = savedProvider
        } else if !envGeminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.translationProvider = .gemini
        } else if !envOpenAIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.translationProvider = .openAI
        } else {
            self.translationProvider = .appleOnDevice
        }

        let savedMode = defaults.string(forKey: Keys.autoTranslationMode).flatMap(AutoTranslationMode.init)
        self.autoTranslationMode = savedMode ?? .realTime

        self.customTranslationStylePrompt = defaults.string(forKey: Keys.customTranslationStylePrompt)
            ?? Self.defaultTranslationPrompt

        self.openSubtitlesAPIKey = defaults.string(forKey: Keys.openSubtitlesAPIKey)
            ?? ProcessInfo.processInfo.environment["OPENSUBTITLES_API_KEY"] ?? ""
        self.openSubtitlesUsername = defaults.string(forKey: Keys.openSubtitlesUsername) ?? ""
        self.openSubtitlesPassword = defaults.string(forKey: Keys.openSubtitlesPassword) ?? ""
        self.autoSearchOnlineSubtitles = defaults.object(forKey: Keys.autoSearchOnlineSubtitles) as? Bool ?? true

        self.enableHardwareDecode = defaults.object(forKey: Keys.enableHardwareDecode) as? Bool ?? true
        self.preferredAudioLanguage = defaults.string(forKey: Keys.preferredAudioLanguage) ?? "auto"

        let savedDisplay = defaults.string(forKey: Keys.subtitleDisplayMode).flatMap(SubtitleDisplayMode.init)
        self.subtitleDisplayMode = savedDisplay ?? .translatedOnly

        let fontSize = defaults.double(forKey: Keys.subtitleFontSize)
        self.subtitleFontSize = fontSize > 0 ? fontSize : 32.0

        let margin = defaults.double(forKey: Keys.subtitleBottomMargin)
        self.subtitleBottomMargin = margin > 0 ? margin : 54.0

        self.subtitleBackgroundOpacity = defaults.object(forKey: Keys.subtitleBackgroundOpacity) as? Double ?? 0.58
        self.subtitleOffsetSeconds = defaults.double(forKey: Keys.subtitleOffsetSeconds)
        self.aacsKeyFilePath = defaults.string(forKey: Keys.aacsKeyFilePath) ?? Self.defaultAACSKeyPath

        if let data = defaults.data(forKey: Keys.recentItems),
           let decoded = try? JSONDecoder().decode([RecentMediaItem].self, from: data) {
            self.recentItems = decoded
        } else {
            self.recentItems = []
        }

        if let data = defaults.data(forKey: Keys.resumePoints),
           let decoded = try? JSONDecoder().decode([String: PlaybackResumePoint].self, from: data) {
            self.resumePoints = decoded
        } else {
            self.resumePoints = [:]
        }

        if let data = defaults.data(forKey: Keys.cachedGeminiModels),
           let decoded = try? JSONDecoder().decode([LLMModelInfo].self, from: data),
           !decoded.isEmpty {
            self.cachedGeminiModels = decoded
        } else {
            self.cachedGeminiModels = Self.defaultGeminiModels
        }

        if let data = defaults.data(forKey: Keys.cachedOpenAIModels),
           let decoded = try? JSONDecoder().decode([LLMModelInfo].self, from: data),
           !decoded.isEmpty {
            self.cachedOpenAIModels = decoded
        } else {
            self.cachedOpenAIModels = Self.defaultOpenAIModels
        }

        let syncTS = defaults.double(forKey: Keys.lastModelCatalogSyncDate)
        self.lastModelCatalogSyncDate = syncTS > 0 ? Date(timeIntervalSince1970: syncTS) : nil
    }

    /// Queries configured LLM providers (Gemini / OpenAI) on startup or manual refresh
    /// and updates the cached model lists so newly released models appear automatically.
    public func refreshAvailableModels(using service: TranslationService = TranslationService()) async {
        guard !isRefreshingModels else { return }
        isRefreshingModels = true
        defer { isRefreshingModels = false }

        var updatedParts: [String] = []
        var firstError: String?

        let trimmedGeminiKey = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedGeminiKey.isEmpty {
            do {
                let liveGemini = try await service.fetchAvailableGeminiModels(apiKey: trimmedGeminiKey)
                if !liveGemini.isEmpty {
                    cachedGeminiModels = liveGemini
                    // Auto-select latest flash if current model is empty or removed from API
                    if geminiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        !liveGemini.contains(where: { $0.id == geminiModel }) {
                        if let preferred = liveGemini.first(where: { $0.id == "gemini-flash-latest" }) ?? liveGemini.first {
                            geminiModel = preferred.id
                        }
                    }
                    updatedParts.append("Gemini \(liveGemini.count)개")
                }
            } catch {
                if translationProvider == .gemini {
                    firstError = error.localizedDescription
                }
            }
        }

        let trimmedOpenAIKey = openAIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLocalOpenAI = openAIBaseURL.contains("localhost") || openAIBaseURL.contains("127.0.0.1")
        if !trimmedOpenAIKey.isEmpty || isLocalOpenAI {
            do {
                let liveOpenAI = try await service.fetchAvailableOpenAIModels(
                    apiKey: trimmedOpenAIKey,
                    baseURL: openAIBaseURL
                )
                if !liveOpenAI.isEmpty {
                    cachedOpenAIModels = liveOpenAI
                    if openAIModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        !liveOpenAI.contains(where: { $0.id == openAIModel }) {
                        if let first = liveOpenAI.first {
                            openAIModel = first.id
                        }
                    }
                    updatedParts.append("OpenAI \(liveOpenAI.count)개")
                }
            } catch {
                if translationProvider == .openAI {
                    firstError = error.localizedDescription
                }
            }
        }

        if !updatedParts.isEmpty {
            lastModelCatalogSyncDate = Date()
            modelSyncStatusMessage = "최신 모델 목록 업데이트 완료 (\(updatedParts.joined(separator: ", ")))"
        } else if let err = firstError {
            modelSyncStatusMessage = "모델 목록 확인 실패: \(err)"
        } else {
            modelSyncStatusMessage = "API 키를 입력하면 최신 모델 목록을 자동으로 불러옵니다."
        }
    }

    public static func resumeKey(for source: MediaSource) -> String {
        switch source {
        case .bluray(let path, let titleIndex):
            return "bluray::\(path)::title\(titleIndex)"
        case .file(let path):
            return "file::\(path)"
        }
    }

    /// Returns a saved resume point only if the position is meaningfully inside the video
    /// (>= 15s from start and not already at the very end).
    public func resumePoint(for source: MediaSource) -> PlaybackResumePoint? {
        guard let point = resumePoints[Self.resumeKey(for: source)] else { return nil }
        guard point.position >= 15.0 else { return nil }
        if point.duration > 60.0 {
            let remaining = point.duration - point.position
            if remaining < 20.0 || (point.position / point.duration) >= 0.98 {
                return nil
            }
        }
        return point
    }

    /// Persists the current playback position for resume-from-last-stop proposals.
    /// Automatically clears the saved point once playback reaches the end (>= 98% or < 15s left).
    public func saveResumePosition(
        _ position: TimeInterval,
        duration: TimeInterval,
        for source: MediaSource,
        mediaTitle: String? = nil
    ) {
        guard position.isFinite && position >= 0 else { return }
        let key = Self.resumeKey(for: source)

        // Clear resume point if near end of playback
        if duration > 60.0 && ((duration - position) < 15.0 || (position / duration) >= 0.98) {
            if resumePoints[key] != nil {
                resumePoints.removeValue(forKey: key)
            }
            updateRecentPosition(0, for: source, mediaTitle: mediaTitle)
            return
        }

        // Ignore very beginning (< 15s) so opening a disc briefly doesn't create noisy resume prompts
        guard position >= 15.0 else { return }

        resumePoints[key] = PlaybackResumePoint(position: position, duration: duration, updatedAt: Date())
        updateRecentPosition(position, for: source, mediaTitle: mediaTitle)
    }

    public func clearResumePoint(for source: MediaSource) {
        let key = Self.resumeKey(for: source)
        resumePoints.removeValue(forKey: key)
        updateRecentPosition(0, for: source, mediaTitle: nil)
    }

    private func updateRecentPosition(_ position: TimeInterval, for source: MediaSource, mediaTitle: String?) {
        let titleIdx: Int
        if case .bluray(_, let idx) = source {
            titleIdx = idx
        } else {
            titleIdx = 0
        }
        if let existingIdx = recentItems.firstIndex(where: { $0.path == source.path }) {
            let old = recentItems[existingIdx]
            let updated = RecentMediaItem(
                path: old.path,
                title: (mediaTitle?.isEmpty == false ? mediaTitle! : old.title),
                isBluray: old.isBluray,
                lastTitleIndex: source.isBluray ? titleIdx : old.lastTitleIndex,
                lastPosition: position,
                lastOpenedAt: Date()
            )
            recentItems[existingIdx] = updated
        }
    }

    public func recordRecent(path: String, title: String, isBluray: Bool, titleIndex: Int = 0, position: TimeInterval? = nil) {
        let preservedPos = position ?? recentItems.first(where: { $0.path == path && $0.lastTitleIndex == titleIndex })?.lastPosition ?? 0
        var updated = recentItems.filter { $0.path != path }
        let item = RecentMediaItem(
            path: path,
            title: title,
            isBluray: isBluray,
            lastTitleIndex: titleIndex,
            lastPosition: preservedPos,
            lastOpenedAt: Date()
        )
        updated.insert(item, at: 0)
        if updated.count > 12 {
            updated = Array(updated.prefix(12))
        }
        recentItems = updated
    }

    public func clearRecents() {
        recentItems = []
        resumePoints = [:]
    }

    private enum Keys {
        static let translationProvider = "brp.translationProvider"
        static let autoTranslationMode = "brp.autoTranslationMode"
        static let geminiAPIKey = "brp.geminiAPIKey"
        static let geminiModel = "brp.geminiModel"
        static let openAIAPIKey = "brp.openAIAPIKey"
        static let openAIBaseURL = "brp.openAIBaseURL"
        static let openAIModel = "brp.openAIModel"
        static let customTranslationStylePrompt = "brp.customTranslationStylePrompt"
        static let openSubtitlesAPIKey = "brp.openSubtitlesAPIKey"
        static let openSubtitlesUsername = "brp.openSubtitlesUsername"
        static let openSubtitlesPassword = "brp.openSubtitlesPassword"
        static let autoSearchOnlineSubtitles = "brp.autoSearchOnlineSubtitles"
        static let enableHardwareDecode = "brp.enableHardwareDecode"
        static let preferredAudioLanguage = "brp.preferredAudioLanguage"
        static let subtitleDisplayMode = "brp.subtitleDisplayMode"
        static let subtitleFontSize = "brp.subtitleFontSize"
        static let subtitleBottomMargin = "brp.subtitleBottomMargin"
        static let subtitleBackgroundOpacity = "brp.subtitleBackgroundOpacity"
        static let subtitleOffsetSeconds = "brp.subtitleOffsetSeconds"
        static let aacsKeyFilePath = "brp.aacsKeyFilePath"
        static let recentItems = "brp.recentItems"
        static let resumePoints = "brp.resumePoints"
        static let cachedGeminiModels = "brp.cachedGeminiModels"
        static let cachedOpenAIModels = "brp.cachedOpenAIModels"
        static let lastModelCatalogSyncDate = "brp.lastModelCatalogSyncDate"
    }
}

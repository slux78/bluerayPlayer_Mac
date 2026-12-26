import Foundation
import Combine

public enum TranslationError: LocalizedError {
    case missingAPIKey(TranslationProvider)
    case appleTranslationUnavailable
    case invalidEndpoint
    case httpError(Int, String)
    case parseError(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "\(provider.shortName) API 키가 설정되지 않았습니다. 설정(⌘,) > 번역 엔진에서 API 키를 입력하거나 'Apple 온디바이스 번역'을 선택해 주세요."
        case .appleTranslationUnavailable:
            return "Apple 온디바이스 번역 세션이 아직 준비되지 않았습니다. 잠시 후 다시 시도하거나 macOS 설정에서 영어-한국어 언어팩을 확인해 주세요."
        case .invalidEndpoint:
            return "올바르지 않은 번역 API 주소입니다."
        case .httpError(let code, let body):
            return "번역 API 오류 (HTTP \(code)): \(body.prefix(240))"
        case .parseError(let msg):
            return "번역 응답 파싱 오류: \(msg)"
        }
    }
}

public struct TranslationConfig: Sendable {
    public let provider: TranslationProvider
    public let geminiAPIKey: String
    public let geminiModel: String
    public let openAIAPIKey: String
    public let openAIBaseURL: String
    public let openAIModel: String
    public let stylePrompt: String

    @MainActor
    public init(from settings: AppSettings) {
        self.provider = settings.translationProvider
        self.geminiAPIKey = settings.geminiAPIKey
        self.geminiModel = settings.geminiModel
        self.openAIAPIKey = settings.openAIAPIKey
        self.openAIBaseURL = settings.openAIBaseURL
        self.openAIModel = settings.openAIModel
        self.stylePrompt = settings.customTranslationStylePrompt
    }

    public init(
        provider: TranslationProvider,
        geminiAPIKey: String = "",
        geminiModel: String = "gemini-flash-latest",
        openAIAPIKey: String = "",
        openAIBaseURL: String = "https://api.openai.com/v1",
        openAIModel: String = "gpt-4o-mini",
        stylePrompt: String = AppSettings.defaultTranslationPrompt
    ) {
        self.provider = provider
        self.geminiAPIKey = geminiAPIKey
        self.geminiModel = geminiModel
        self.openAIAPIKey = openAIAPIKey
        self.openAIBaseURL = openAIBaseURL
        self.openAIModel = openAIModel
        self.stylePrompt = stylePrompt
    }
}

public struct TranslationContextPair: Sendable {
    public let original: String
    public let translated: String

    public init(original: String, translated: String) {
        self.original = original
        self.translated = translated
    }
}

/// Bridges SwiftUI's `.translationTask` (macOS 15+ Apple Translation framework)
/// into async Swift calls inside `TranslationService` using persistent per-language sessions (`en->ko`, `ja->ko`).
@MainActor
public final class AppleTranslationBridge: ObservableObject {
    public static let shared = AppleTranslationBridge()

    public struct Request: Identifiable, Sendable {
        public let id = UUID()
        public let sourceLanguage: String
        public let texts: [String]
        let continuation: CheckedContinuation<[String], Error>

        public func resolve(with result: Result<[String], Error>) {
            switch result {
            case .success(let translated):
                continuation.resume(returning: translated)
            case .failure(let err):
                continuation.resume(throwing: err)
            }
        }
    }

    @Published public var isSessionReady: Bool = false
    @Published public var needsActivationTick: Int = 0

    private var pendingByLang: [String: [Request]] = [:]
    private var waitersByLang: [String: CheckedContinuation<Request?, Never>] = [:]

    public init() {}

    public func translate(_ texts: [String], sourceLanguage: String = "en") async throws -> [String] {
        let lang = (sourceLanguage == "ja" || sourceLanguage == "jpn") ? "ja" : "en"
        return try await withCheckedThrowingContinuation { continuation in
            let req = Request(sourceLanguage: lang, texts: texts, continuation: continuation)
            if let waiter = waitersByLang.removeValue(forKey: lang) {
                waiter.resume(returning: req)
            } else {
                pendingByLang[lang, default: []].append(req)
                needsActivationTick &+= 1
            }
        }
    }

    /// Awaits the next queued translation request for a specific source language (`"en"` or `"ja"`).
    public func nextRequest(for sourceLanguage: String) async -> Request? {
        if var list = pendingByLang[sourceLanguage], !list.isEmpty {
            let first = list.removeFirst()
            pendingByLang[sourceLanguage] = list
            return first
        }
        return await withCheckedContinuation { cont in
            self.waitersByLang[sourceLanguage] = cont
        }
    }
}

/// Context-aware movie subtitle translation engine supporting Gemini, OpenAI (and local OpenAI-compatible LLMs),
/// and macOS native Apple on-device Translation.
public final class TranslationService: Sendable {
    private let session: URLSession
    private let appleBridge: AppleTranslationBridge?

    public init(
        session: URLSession = .shared,
        appleBridge: AppleTranslationBridge? = nil
    ) {
        self.session = session
        self.appleBridge = appleBridge
    }

    /// Translates a batch of subtitle lines (English or Japanese) into natural Korean, preserving dialogue continuity.
    public func translateBatch(
        lines: [String],
        movieTitle: String,
        sourceLanguage: String = "en",
        previousContext: [TranslationContextPair] = [],
        upcomingContext: [String] = [],
        config: TranslationConfig
    ) async throws -> [String] {
        guard !lines.isEmpty else { return [] }

        switch config.provider {
        case .appleOnDevice:
            return try await translateWithApple(lines: lines, sourceLanguage: sourceLanguage)
        case .gemini:
            if config.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return try await translateWithApple(lines: lines, sourceLanguage: sourceLanguage)
            }
            return try await translateWithGemini(
                lines: lines,
                movieTitle: movieTitle,
                sourceLanguage: sourceLanguage,
                previousContext: previousContext,
                upcomingContext: upcomingContext,
                config: config
            )
        case .openAI:
            let base = config.openAIBaseURL.lowercased()
            let isLocal = base.contains("localhost") || base.contains("127.0.0.1")
            if !isLocal && config.openAIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return try await translateWithApple(lines: lines, sourceLanguage: sourceLanguage)
            }
            return try await translateWithOpenAI(
                lines: lines,
                movieTitle: movieTitle,
                sourceLanguage: sourceLanguage,
                previousContext: previousContext,
                upcomingContext: upcomingContext,
                config: config
            )
        }
    }

    /// Translates a single live subtitle line with rolling recent dialogue context.
    public func translateLiveLine(
        text: String,
        movieTitle: String,
        sourceLanguage: String = "en",
        recentHistory: [TranslationContextPair],
        config: TranslationConfig
    ) async throws -> String {
        let translated = try await translateBatch(
            lines: [text],
            movieTitle: movieTitle,
            sourceLanguage: sourceLanguage,
            previousContext: Array(recentHistory.suffix(6)),
            upcomingContext: [],
            config: config
        )
        return translated.first ?? text
    }

    public func testConnection(config: TranslationConfig) async throws -> String {
        let sample = ["We're gonna need a bigger boat."]
        let result: [String]
        switch config.provider {
        case .gemini:
            // Never silently fall back to Apple Translate during a Gemini connection test!
            result = try await translateWithGemini(
                lines: sample,
                movieTitle: "Jaws",
                sourceLanguage: "en",
                previousContext: [],
                upcomingContext: [],
                config: config
            )
        case .openAI:
            result = try await translateWithOpenAI(
                lines: sample,
                movieTitle: "Jaws",
                sourceLanguage: "en",
                previousContext: [],
                upcomingContext: [],
                config: config
            )
        case .appleOnDevice:
            result = try await translateWithApple(lines: sample, sourceLanguage: "en")
        }
        return "[\(config.provider.shortName)] \(result.first ?? "")"
    }

    // MARK: - Live Model Catalog Discovery (Auto-fetched on Startup & Manual Refresh)

    /// Fetches the latest live text-generation Gemini models from Google AI Studio using `x-goog-api-key`.
    public func fetchAvailableGeminiModels(apiKey: String) async throws -> [LLMModelInfo] {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TranslationError.missingAPIKey(.gemini)
        }
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=100") else {
            throw TranslationError.invalidEndpoint
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue(trimmed, forHTTPHeaderField: "x-goog-api-key")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.parseError("모델 목록 응답 없음")
        }
        guard (200..<300).contains(http.statusCode) else {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            throw TranslationError.httpError(http.statusCode, errBody)
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawModels = root["models"] as? [[String: Any]] else {
            throw TranslationError.parseError("Gemini 모델 목록 JSON 파싱 실패")
        }

        let excludedSubstrings = [
            "tts", "image", "audio", "embedding", "transcribe",
            "robotics", "computer-use", "nano-banana", "customtools",
            "vision", "aqa", "bison", "gecko", "veo", "imagen", "lyria"
        ]

        var models: [LLMModelInfo] = []
        var seen = Set<String>()

        for item in rawModels {
            guard let fullName = item["name"] as? String else { continue }
            let methods = item["supportedGenerationMethods"] as? [String] ?? []
            guard methods.contains("generateContent") else { continue }

            let id = fullName.replacingOccurrences(of: "models/", with: "")
            let lower = id.lowercased()
            guard lower.hasPrefix("gemini-") else { continue }
            if excludedSubstrings.contains(where: { lower.contains($0) }) { continue }
            if seen.contains(id) { continue }
            seen.insert(id)

            let disp = (item["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            models.append(LLMModelInfo(id: id, displayName: disp))
        }

        return Self.sortGeminiModels(models)
    }

    /// Fetches available chat/translation models from an OpenAI-compatible `/models` endpoint (OpenAI, Ollama, LM Studio).
    public func fetchAvailableOpenAIModels(apiKey: String, baseURL: String) async throws -> [LLMModelInfo] {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let isLocal = base.contains("localhost") || base.contains("127.0.0.1")
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isLocal && trimmedKey.isEmpty {
            throw TranslationError.missingAPIKey(.openAI)
        }

        let endpointStr = base.hasSuffix("/models") ? base : "\(base)/models"
        guard let url = URL(string: endpointStr) else {
            throw TranslationError.invalidEndpoint
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.parseError("OpenAI 모델 목록 응답 없음")
        }
        guard (200..<300).contains(http.statusCode) else {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            throw TranslationError.httpError(http.statusCode, errBody)
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawData = root["data"] as? [[String: Any]] else {
            throw TranslationError.parseError("OpenAI 모델 목록 JSON 파싱 실패")
        }

        let excluded = [
            "embedding", "whisper", "tts", "dall-e", "moderation",
            "audio", "realtime", "transcribe", "davinci", "babbage", "sora", "image"
        ]

        var models: [LLMModelInfo] = []
        var seen = Set<String>()
        for item in rawData {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let lower = id.lowercased()
            if excluded.contains(where: { lower.contains($0) }) { continue }
            if seen.contains(id) { continue }
            seen.insert(id)
            models.append(LLMModelInfo(id: id, displayName: id))
        }

        return models.sorted { $0.id.localizedStandardCompare($1.id) == .orderedDescending }
    }

    public static func sortGeminiModels(_ models: [LLMModelInfo]) -> [LLMModelInfo] {
        func rank(_ id: String) -> (Int, Double, Int, String) {
            let lower = id.lowercased()
            // Group 0: Always-fresh "-latest" aliases first
            if lower == "gemini-flash-latest" { return (0, 999, 0, lower) }
            if lower == "gemini-flash-lite-latest" { return (0, 998, 0, lower) }
            if lower == "gemini-pro-latest" { return (0, 997, 0, lower) }

            // Extract numeric version e.g. "gemini-4-neon" -> 4.0, "gemini-3.5-flash" -> 3.5
            var version = 0.0
            if let match = lower.range(of: #"gemini-(\d+(?:\.\d+)?)"#, options: .regularExpression) {
                let numStr = String(lower[match]).replacingOccurrences(of: "gemini-", with: "")
                version = Double(numStr) ?? 0.0
            }
            let isPreview = lower.contains("preview") || lower.contains("exp") ? 1 : 0
            // Group 1: Newest versions first, stable before preview
            return (1, -version, isPreview, lower)
        }

        return models.sorted { a, b in
            let ra = rank(a.id)
            let rb = rank(b.id)
            if ra.0 != rb.0 { return ra.0 < rb.0 }
            if ra.1 != rb.1 { return ra.1 < rb.1 }
            if ra.2 != rb.2 { return ra.2 < rb.2 }
            return ra.3 < rb.3
        }
    }

    // MARK: - Prompt Construction

    public static func buildUserPrompt(
        lines: [String],
        movieTitle: String,
        sourceLanguage: String = "en",
        previousContext: [TranslationContextPair],
        upcomingContext: [String]
    ) -> String {
        let isJapanese = (sourceLanguage == "ja" || sourceLanguage == "jpn")
        let langTag = isJapanese ? "JA" : "EN"
        let jsonKey = isJapanese ? "ja" : "en"

        var sections: [String] = []
        if !movieTitle.isEmpty {
            sections.append("작품 제목: \(movieTitle)")
        }

        if !previousContext.isEmpty {
            let prevStr = previousContext.map { "- \(langTag): \($0.original) => KO: \($0.translated)" }.joined(separator: "\n")
            sections.append("[이전 대사 문맥 (번역 대상 아님, 말투·인물 관계 참고용)]\n\(prevStr)")
        }

        let targetItems: [[String: Any]] = lines.enumerated().map { idx, text in
            ["id": idx, jsonKey: text]
        }
        let targetJSON = (try? JSONSerialization.data(withJSONObject: targetItems, options: [.prettyPrinted]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        sections.append("[번역할 대사 목록]\n\(targetJSON)")

        if !upcomingContext.isEmpty {
            let nextStr = upcomingContext.map { "- \($0)" }.joined(separator: "\n")
            sections.append("[다음 대사 미리보기 (번역 대상 아님, 문맥 참고용)]\n\(nextStr)")
        }

        sections.append("""
        반드시 JSON 객체 형식으로만 응답하세요:
        {"translations": [{"id": 0, "ko": "번역된 한국어 자막"}]}
        모든 id(0부터 \(lines.count - 1)까지)를 빠짐없이 순서대로 포함하세요.
        """)

        return sections.joined(separator: "\n\n")
    }

    private static func buildSystemPrompt(base: String, sourceLanguage: String) -> String {
        let isJapanese = (sourceLanguage == "ja" || sourceLanguage == "jpn")
        guard isJapanese else { return base }
        return base + """


        [일본어 음성인식(Whisper) 자막 전용 추가 규칙]
        1. 원문이 일본어 음성인식(ASR) 결과이므로, 발음이 비슷한 동음이의어·고유명사 오인식(예: 剣↔件, 英兵↔衛兵, 収納線↔消耗戦, 葬送↔早々, 캐릭터·마법·지명 오타 등)은 작품 제목과 앞뒤 대사 문맥을 보고 올바른 의미로 자연스럽게 보정하며, 널리 알려진 애니메이션·영화의 작품명·인물명·고유명사는 공식 한국어 정발 표기(예: 葬送のフリーレン → 장송의 프리렌)를 따르세요.
        2. 일본어 어미의 높임말/반말 구분을 철저히 지키세요:
           - 평어·반말(常体: ~だ, ~た, ~る, ~な, ~ぜ, ~ぞ, ~よ, ~か 등)은 반드시 자연스러운 한국어 반말·구어체(~야, ~했어, ~군, ~네, ~잖아, ~지 등)로 번역하고, 절대로 '~합니다/~습니다' 정중체로 높이지 마세요.
           - 정중어·경어(丁寧語/敬語: ~です, ~ます, ~ございます 등)만 자연스러운 한국어 해요체/존댓말로 번역하세요.
        3. 딱딱한 문어체('~하는 것입니다', '~하였습니다')를 피하고, 실제 공식 OTT 한국어 자막처럼 간결하고 생동감 있는 구어체로 다듬으세요.
        4. 한 문장이 인접한 여러 id로 끊겨 있을 때는 각 줄을 억지로 독립 문장으로 끝맺지 말고, 앞뒤 줄이 자연스럽게 이어지는 한국어 자막으로 나누어 번역하세요.
        5. 캐릭터 간 관계와 말투를 앞뒤 문맥에 맞춰 일관되게 유지하세요.
        """
    }

    public static func parseStructuredTranslations(from rawText: String, expectedCount: Int) throws -> [String] {
        var cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip markdown code fences if present
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if cleaned.hasSuffix("```") {
                cleaned = String(cleaned.dropLast(3))
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let data = cleaned.data(using: .utf8) else {
            throw TranslationError.parseError("UTF-8 변환 실패")
        }

        // Format A: {"translations": [{"id": 0, "ko": "..."}]}
        if let obj = try? JSONDecoder().decode(TranslationResponseWrapper.self, from: data) {
            return mapItems(obj.translations, expectedCount: expectedCount)
        }
        // Format B: [{"id": 0, "ko": "..."}]
        if let arr = try? JSONDecoder().decode([TranslationResponseItem].self, from: data) {
            return mapItems(arr, expectedCount: expectedCount)
        }
        // Format C: JSON embedded inside extra prose
        if let start = cleaned.firstIndex(of: "{"),
           let end = cleaned.lastIndex(of: "}") {
            let sub = String(cleaned[start...end])
            if let subData = sub.data(using: .utf8),
               let obj = try? JSONDecoder().decode(TranslationResponseWrapper.self, from: subData) {
                return mapItems(obj.translations, expectedCount: expectedCount)
            }
        }
        throw TranslationError.parseError("JSON 번역 결과를 해석할 수 없습니다.")
    }

    private static func mapItems(_ items: [TranslationResponseItem], expectedCount: Int) -> [String] {
        var result = [String](repeating: "", count: expectedCount)
        for item in items {
            if item.id >= 0 && item.id < expectedCount {
                result[item.id] = item.ko.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return result
    }

    // MARK: - Apple On-Device Translation

    private func translateWithApple(lines: [String], sourceLanguage: String) async throws -> [String] {
        let bridge: AppleTranslationBridge
        if let injected = appleBridge {
            bridge = injected
        } else {
            bridge = await MainActor.run { AppleTranslationBridge.shared }
        }
        return try await bridge.translate(lines, sourceLanguage: sourceLanguage)
    }

    // MARK: - Gemini API (supports both AI Studio `AIza...` keys and Vertex AI Express `AQ....` keys)

    private func translateWithGemini(
        lines: [String],
        movieTitle: String,
        sourceLanguage: String,
        previousContext: [TranslationContextPair],
        upcomingContext: [String],
        config: TranslationConfig
    ) async throws -> [String] {
        let key = config.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw TranslationError.missingAPIKey(.gemini)
        }

        let rawModel = config.geminiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = rawModel.isEmpty ? "gemini-flash-latest" : rawModel
        guard !model.contains(" "),
              model == model.lowercased(),
              let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw TranslationError.parseError("올바르지 않은 Gemini 모델 ID입니다: '\(model)'. 설정(⌘,)에서 'gemini-flash-latest' 또는 'gemini-3.5-flash' 같은 공식 소문자 모델명을 선택해 주세요.")
        }

        let srcLabel = (sourceLanguage == "ja" || sourceLanguage == "jpn") ? "일본어 원문" : "영어 원문"
        let systemPrompt = Self.buildSystemPrompt(base: config.stylePrompt, sourceLanguage: sourceLanguage)
        let userPrompt = "원문 언어: \(srcLabel)\n\n" + Self.buildUserPrompt(
            lines: lines,
            movieTitle: movieTitle,
            sourceLanguage: sourceLanguage,
            previousContext: previousContext,
            upcomingContext: upcomingContext
        )

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": userPrompt]]
                ]
            ],
            "generationConfig": [
                "temperature": 0.3,
                "responseMimeType": "application/json"
            ]
        ]

        // Always try Google AI Studio (`generativelanguage.googleapis.com`) first using the
        // `x-goog-api-key` header (required for modern 2026 `AQ.` Gemini API keys as well as legacy keys),
        // then fall back to Vertex AI Express (`aiplatform.googleapis.com`) if needed.
        let aiStudioURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent")
        let vertexExpressURL = URL(string: "https://aiplatform.googleapis.com/v1/publishers/google/models/\(encodedModel):generateContent")
        let endpointURLs = [aiStudioURL, vertexExpressURL].compactMap { $0 }
        guard !endpointURLs.isEmpty else {
            throw TranslationError.invalidEndpoint
        }

        var lastError: Error = TranslationError.invalidEndpoint
        for url in endpointURLs {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 90
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                lastError = TranslationError.parseError("응답 없음")
                continue
            }
            if !(200..<300).contains(http.statusCode) {
                let errBody = String(data: data, encoding: .utf8) ?? ""
                lastError = TranslationError.httpError(http.statusCode, errBody)
                // Only fall back to Vertex Express on auth errors (401/403).
                // On 404 (deprecated/unknown model on AI Studio), surface the exact message immediately!
                if http.statusCode == 401 || http.statusCode == 403 {
                    continue
                }
                throw lastError
            }

            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = root["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let text = parts.first?["text"] as? String else {
                throw TranslationError.parseError("Gemini 응답에서 텍스트를 찾을 수 없습니다.")
            }

            let mapped = try Self.parseStructuredTranslations(from: text, expectedCount: lines.count)
            return zip(lines, mapped).map { orig, ko in ko.isEmpty ? orig : ko }
        }

        throw lastError
    }

    // MARK: - OpenAI / Compatible LLM API

    private func translateWithOpenAI(
        lines: [String],
        movieTitle: String,
        sourceLanguage: String,
        previousContext: [TranslationContextPair],
        upcomingContext: [String],
        config: TranslationConfig
    ) async throws -> [String] {
        let base = config.openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let isLocal = base.contains("localhost") || base.contains("127.0.0.1")
        let key = config.openAIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isLocal && key.isEmpty {
            throw TranslationError.missingAPIKey(.openAI)
        }

        let endpointStr = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
        guard let url = URL(string: endpointStr) else {
            throw TranslationError.invalidEndpoint
        }

        let systemPrompt = Self.buildSystemPrompt(base: config.stylePrompt, sourceLanguage: sourceLanguage)
        let userPrompt = Self.buildUserPrompt(
            lines: lines,
            movieTitle: movieTitle,
            sourceLanguage: sourceLanguage,
            previousContext: previousContext,
            upcomingContext: upcomingContext
        )

        let model = config.openAIModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "gpt-4o-mini"
            : config.openAIModel.trimmingCharacters(in: .whitespacesAndNewlines)

        let body: [String: Any] = [
            "model": model,
            "temperature": 0.3,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.parseError("응답 없음")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw TranslationError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw TranslationError.parseError("OpenAI 응답에서 메시지를 찾을 수 없습니다.")
        }

        let mapped = try Self.parseStructuredTranslations(from: text, expectedCount: lines.count)
        return zip(lines, mapped).map { orig, ko in ko.isEmpty ? orig : ko }
    }
}

private struct TranslationResponseWrapper: Decodable {
    let translations: [TranslationResponseItem]
}

private struct TranslationResponseItem: Decodable {
    let id: Int
    let ko: String
}

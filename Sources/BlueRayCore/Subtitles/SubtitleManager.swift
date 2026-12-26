import Foundation
import Combine

/// Orchestrates embedded subtitles (Text & Blu-ray PGS), external files,
/// OpenSubtitles online search, Apple Vision OCR, pre-translation caching,
/// and live real-time Korean translation.
@MainActor
public final class SubtitleManager: ObservableObject {
    @Published public private(set) var availableTracks: [SubtitleTrackOption] = []
    @Published public private(set) var selectedTrackID: String?
    @Published public private(set) var activePresentation = ActiveSubtitlePresentation()
    @Published public private(set) var cues: [SubtitleCue] = []
    @Published public var isLiveTranslationEnabled: Bool = false
    @Published public var isSubtitlesVisible: Bool = true
    @Published public private(set) var statusBanner: String?

    // Online Search State
    @Published public private(set) var isSearchingOnline: Bool = false
    @Published public private(set) var onlineResults: [OnlineSubtitleResult] = []
    @Published public private(set) var onlineSearchError: String?

    // Pre-Translation Job State
    @Published public private(set) var preTranslationProgress = TranslationJobProgress()

    // Progressive Persistent Subtitle File Cache State
    @Published public private(set) var savedTranslatedCueCount: Int = 0
    @Published public private(set) var isCacheComplete: Bool = false
    @Published public private(set) var savedSubtitleFileURL: URL?

    public var onSelectEmbeddedStream: ((Int) -> Void)?

    private let settings: AppSettings
    private let cache: SubtitleCache
    private let ocrEngine: PGSOCREngine
    private let onlineService: OnlineSubtitleService
    private let translationService: TranslationService
    private let audioSubtitleGenerator: AudioSubtitleGenerator

    private var currentSource: MediaSource?
    private var currentMediaTitle: String = ""
    private var currentPlaybackTime: TimeInterval = 0.0

    // Live embedded subtitle state
    private var liveTextCue: SubtitleCue?
    private var liveBitmapOverlay: PGSBitmapOverlay?
    private var liveTranslationCache: [String: String] = [:]
    private var recentDialogueHistory: [TranslationContextPair] = []
    private var liveTask: Task<Void, Never>?
    private var preTranslateTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var hasUnsavedLiveChanges: Bool = false
    private var lastRecordedLiveCueID: UUID?
    private var lastLiveOCRSignature: String = ""
    private var settingsCancellables: Set<AnyCancellable> = []

    public init(
        settings: AppSettings? = nil,
        cache: SubtitleCache = .shared,
        ocrEngine: PGSOCREngine = PGSOCREngine(),
        onlineService: OnlineSubtitleService = OnlineSubtitleService(),
        translationService: TranslationService = TranslationService(),
        audioSubtitleGenerator: AudioSubtitleGenerator = AudioSubtitleGenerator()
    ) {
        self.settings = settings ?? .shared
        self.cache = cache
        self.ocrEngine = ocrEngine
        self.onlineService = onlineService
        self.translationService = translationService
        self.audioSubtitleGenerator = audioSubtitleGenerator

        self.settings.$subtitleOffsetSeconds
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.updateActiveSubtitle(at: self.currentPlaybackTime)
                }
            }
            .store(in: &settingsCancellables)

        self.settings.$subtitleDisplayMode
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.updateActiveSubtitle(at: self.currentPlaybackTime)
                }
            }
            .store(in: &settingsCancellables)
    }

    public var selectedTrack: SubtitleTrackOption? {
        guard let id = selectedTrackID else { return nil }
        return availableTracks.first { $0.id == id }
    }

    public var hasKoreanSubtitle: Bool {
        availableTracks.contains { $0.isKorean }
    }

    public var preferredEnglishTrack: SubtitleTrackOption? {
        availableTracks.first(where: { $0.isEnglish && !$0.isKorean })
            ?? availableTracks.first(where: { !$0.isKorean })
    }

    // MARK: - Media Lifecycle

    public func configureForMedia(
        source: MediaSource,
        title: String,
        embeddedStreams: [MediaStreamInfo]
    ) {
        reset()
        self.currentSource = source
        self.currentMediaTitle = title

        var tracks: [SubtitleTrackOption] = []

        // 1. Cached translated Korean subtitle (complete pre-translation OR partial live-accumulated cache!)
        var cachedDocPair = cache.loadTranslatedDocument(for: source)
        // If an audio-extracted WAV exists and this cached subtitle hasn't been WAV speech-onset aligned yet,
        // automatically tighten its timestamps & collapse any Whisper repetition loops once and persist!
        if let (rawDoc, cachedSRT) = cachedDocPair,
           rawDoc.syncRefined != true,
           let wavURL = cache.existingAudioWAVURL(for: source) {
            let aligned = AudioSubtitleGenerator.refineCuesWithWAV(rawDoc.cues, wavURL: wavURL)
            if !aligned.isEmpty,
               let savedURL = try? cache.saveTranslatedCues(
                   aligned,
                   for: source,
                   mediaTitle: rawDoc.mediaTitle.isEmpty ? title : rawDoc.mediaTitle,
                   isComplete: rawDoc.isComplete,
                   syncRefined: true
               ) {
                var updatedDoc = rawDoc
                updatedDoc.cues = aligned
                updatedDoc.syncRefined = true
                cachedDocPair = (updatedDoc, savedURL)
            } else {
                _ = cachedSRT
            }
        }
        if let (doc, cachedSRT) = cachedDocPair {
            savedTranslatedCueCount = doc.cues.filter { ($0.translatedText ?? "").isEmpty == false }.count
            isCacheComplete = doc.isComplete
            savedSubtitleFileURL = cachedSRT
            tracks.append(SubtitleTrackOption(
                id: "cached-translated-ko",
                title: doc.isComplete
                    ? "저장된 한글 번역 자막 (\(doc.cues.count)줄 · 전체)"
                    : "저장된 한글 번역 자막 (\(doc.cues.count)줄 · 이어서 자동 저장)",
                language: "kor",
                isKorean: true,
                isEnglish: false,
                source: .translatedCache(
                    sourceDescription: doc.isComplete ? "전체 번역 캐시" : "실시간 누적 캐시",
                    cachedURL: cachedSRT
                )
            ))
        }

        // 2. Cached previously downloaded online subtitles
        for url in cache.cachedOnlineSubtitles(for: source) {
            let isKo = url.lastPathComponent.contains(".online.ko.")
            tracks.append(SubtitleTrackOption(
                id: "cached-online-\(url.lastPathComponent)",
                title: isKo ? "다운로드된 한글 자막 (캐시)" : "다운로드된 온라인 자막",
                language: isKo ? "kor" : "eng",
                isKorean: isKo,
                isEnglish: !isKo,
                source: .externalFile(url: url)
            ))
        }

        // 3. Sidecar local subtitle files (.srt, .ass, .vtt, .smi)
        for url in cache.discoverSidecarSubtitles(for: source) {
            let name = url.lastPathComponent
            let sample = (try? SubtitleParser.loadCues(from: url).prefix(3).map(\.originalText).joined(separator: " ")) ?? ""
            let isKo = name.lowercased().contains("ko") || name.contains("한글") || SubtitleParser.containsKorean(sample)
            let isEn = name.lowercased().contains("en") || !isKo
            tracks.append(SubtitleTrackOption(
                id: "sidecar-\(url.path)",
                title: "외부 파일 · \(name)",
                language: isKo ? "kor" : "eng",
                isKorean: isKo,
                isEnglish: isEn,
                source: .externalFile(url: url)
            ))
        }

        // 4. Embedded streams (text & Blu-ray PGS bitmap)
        for stream in embeddedStreams {
            let isBitmap = stream.kind == .subtitleBitmap
            tracks.append(SubtitleTrackOption(
                id: "embedded-\(stream.streamIndex)",
                title: "내장 · \(stream.displayLabel)",
                language: stream.language,
                isKorean: stream.isKorean,
                isEnglish: stream.isEnglish,
                source: .embedded(streamIndex: stream.streamIndex, isBitmap: isBitmap)
            ))
        }

        self.availableTracks = tracks

        // Smart Auto-Selection Pipeline:
        // Priority 1: Native Korean track, local Korean sidecar, OR complete saved Korean translation cache
        if let koTrack = tracks.first(where: { track in
            guard track.isKorean else { return false }
            if case .translatedCache = track.source {
                return cachedDocPair?.0.isComplete == true
            }
            return true
        }) {
            selectTrack(koTrack)
            statusBanner = "한글 자막 자동 선택: \(koTrack.title)"
            return
        }

        // Priority 2: Partial saved live-translation cache exists -> load saved cues immediately,
        // and keep embedded English track active so ONLY missing timestamps get live-translated & saved!
        if let (doc, cachedSRT) = cachedDocPair, !doc.isComplete {
            loadPartialCacheWithLiveFallback(doc: doc, cachedURL: cachedSRT)
            return
        }

        // Priority 3: No Korean track or saved cache yet -> select English track & auto-translate (saving every line!)
        if let engTrack = preferredEnglishTrack {
            selectTrack(engTrack)

            switch settings.autoTranslationMode {
            case .realTime:
                isLiveTranslationEnabled = true
                statusBanner = "실시간 번역 + 자동 자막 파일 저장 활성화 (\(settings.translationProvider.shortName))"
            case .preTranslate:
                isLiveTranslationEnabled = true
                statusBanner = "한글 자막 없음 · 영문 자막 사전 번역 시작 중..."
                startPreTranslation(for: engTrack)
            case .manual:
                statusBanner = "한글 자막이 없습니다. 자막 패널에서 인터넷 검색 또는 번역을 시작할 수 있습니다."
            }
        } else {
            statusBanner = "내장 자막이 없습니다. 인터넷 자막 검색을 사용해 보세요."
        }

        // Optional background auto-search on OpenSubtitles if API key is configured
        if settings.autoSearchOnlineSubtitles && !settings.openSubtitlesAPIKey.isEmpty {
            let parsed = OnlineSubtitleService.parseQueryAndYear(from: title)
            Task {
                await searchOnlineSubtitles(query: parsed.query, year: parsed.year, language: "ko", silent: true)
            }
        }
    }

    public func reset() {
        flushLiveCacheNow()
        liveTask?.cancel()
        liveTask = nil
        preTranslateTask?.cancel()
        preTranslateTask = nil
        persistTask?.cancel()
        persistTask = nil

        availableTracks = []
        selectedTrackID = nil
        cues = []
        activePresentation = ActiveSubtitlePresentation()
        liveTextCue = nil
        liveBitmapOverlay = nil
        liveTranslationCache = [:]
        recentDialogueHistory = []
        isLiveTranslationEnabled = false
        statusBanner = nil
        onlineResults = []
        onlineSearchError = nil
        preTranslationProgress = TranslationJobProgress()
        savedTranslatedCueCount = 0
        isCacheComplete = false
        savedSubtitleFileURL = nil
        hasUnsavedLiveChanges = false
        lastRecordedLiveCueID = nil
        lastLiveOCRSignature = ""
    }

    private func loadPartialCacheWithLiveFallback(doc: TranslatedCacheDocument, cachedURL: URL) {
        cues = doc.cues.sorted { $0.startTime < $1.startTime }
        savedTranslatedCueCount = cues.filter { ($0.translatedText ?? "").isEmpty == false }.count
        isCacheComplete = false
        savedSubtitleFileURL = cachedURL

        for cue in cues {
            if let ko = cue.translatedText, !ko.isEmpty {
                liveTranslationCache[cue.originalText] = ko
            }
        }
        recentDialogueHistory = cues.suffix(6).compactMap { cue in
            guard let ko = cue.translatedText, !ko.isEmpty else { return nil }
            return TranslationContextPair(original: cue.originalText, translated: ko)
        }

        selectedTrackID = "cached-translated-ko"
        isSubtitlesVisible = true
        if let engTrack = preferredEnglishTrack, let streamIdx = engTrack.streamIndex {
            onSelectEmbeddedStream?(streamIdx)
            isLiveTranslationEnabled = (settings.autoTranslationMode != .manual)
        } else {
            onSelectEmbeddedStream?(-1)
            isLiveTranslationEnabled = false
        }
        statusBanner = "저장된 한글 자막 \(savedTranslatedCueCount)줄 불러옴 · 없는 구간만 자동 실시간 번역 후 저장"
        updateActiveSubtitle(at: currentPlaybackTime)
    }

    /// Saves accumulated live translations immediately to disk (.ko.srt + .ko.json).
    public func flushLiveCacheNow() {
        persistTask?.cancel()
        persistTask = nil
        guard hasUnsavedLiveChanges, let source = currentSource else { return }
        let translatedOnly = cues.filter { ($0.translatedText ?? "").isEmpty == false }
        guard !translatedOnly.isEmpty else { return }
        hasUnsavedLiveChanges = false

        if let url = try? cache.saveTranslatedCues(
            cues,
            for: source,
            mediaTitle: currentMediaTitle,
            isComplete: isCacheComplete
        ) {
            savedSubtitleFileURL = url
            savedTranslatedCueCount = translatedOnly.count
            ensureCachedTrackOptionPresent(url: url, cueCount: translatedOnly.count, isComplete: isCacheComplete)
        }
    }

    public func clearSavedTranslationCache() {
        guard let source = currentSource else { return }
        persistTask?.cancel()
        persistTask = nil
        cache.clearTranslatedCache(for: source)
        cues = []
        liveTranslationCache = [:]
        recentDialogueHistory = []
        savedTranslatedCueCount = 0
        isCacheComplete = false
        savedSubtitleFileURL = nil
        hasUnsavedLiveChanges = false
        lastRecordedLiveCueID = nil
        availableTracks.removeAll { $0.id == "cached-translated-ko" }

        if let eng = preferredEnglishTrack {
            selectTrack(eng)
            isLiveTranslationEnabled = true
        }
        statusBanner = "저장된 번역 자막 캐시를 초기화했습니다."
    }

    private func schedulePersistLiveCache() {
        hasUnsavedLiveChanges = true
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.flushLiveCacheNow()
        }
    }

    private func ensureCachedTrackOptionPresent(url: URL, cueCount: Int, isComplete: Bool) {
        let option = SubtitleTrackOption(
            id: "cached-translated-ko",
            title: isComplete
                ? "저장된 한글 번역 자막 (\(cueCount)줄 · 전체)"
                : "저장된 한글 번역 자막 (\(cueCount)줄 · 이어서 자동 저장)",
            language: "kor",
            isKorean: true,
            isEnglish: false,
            source: .translatedCache(sourceDescription: isComplete ? "전체 번역 캐시" : "실시간 누적 캐시", cachedURL: url)
        )
        if let idx = availableTracks.firstIndex(where: { $0.id == option.id }) {
            availableTracks[idx] = option
        } else {
            availableTracks.insert(option, at: 0)
        }
    }

    /// Inserts or updates a live-translated cue into `cues` (sorted by `startTime`) and persists it to the subtitle file.
    private func recordLiveTranslatedCue(
        startTime: TimeInterval,
        endTime: TimeInterval,
        originalText: String,
        translatedText: String
    ) {
        let safeEnd = max(endTime, startTime + 1.0)
        // Update existing cue if same timestamp window & original text
        if let existingIdx = cues.firstIndex(where: {
            abs($0.startTime - startTime) < 0.45 && $0.originalText == originalText
        }) {
            cues[existingIdx].translatedText = translatedText
            cues[existingIdx].endTime = max(cues[existingIdx].endTime, safeEnd)
            lastRecordedLiveCueID = cues[existingIdx].id
        } else {
            let newCue = SubtitleCue(
                startTime: startTime,
                endTime: safeEnd,
                originalText: originalText,
                translatedText: translatedText
            )
            // Keep cues sorted by startTime for fast binary search
            let insertIdx = cues.firstIndex(where: { $0.startTime > startTime }) ?? cues.count
            cues.insert(newCue, at: insertIdx)
            lastRecordedLiveCueID = newCue.id
        }
        savedTranslatedCueCount = cues.filter { ($0.translatedText ?? "").isEmpty == false }.count
        schedulePersistLiveCache()
    }

    /// Returns true if a saved Korean subtitle cue already covers `pts` (so OCR & translation can be skipped completely!).
    private func hasSavedTranslatedCue(near pts: TimeInterval) -> Bool {
        if let idx = findCueIndex(at: pts),
           let ko = cues[idx].translatedText,
           !ko.isEmpty {
            return true
        }
        // Also check within ±0.35s in case of slight PGS packet vs display PTS jitter
        return cues.contains { cue in
            guard let ko = cue.translatedText, !ko.isEmpty else { return false }
            return abs(cue.startTime - pts) <= 0.35
        }
    }

    // MARK: - Track Selection & External Loading

    public func disableSubtitles() {
        selectedTrackID = nil
        isSubtitlesVisible = false
        cues = []
        liveTextCue = nil
        liveBitmapOverlay = nil
        activePresentation = ActiveSubtitlePresentation()
        onSelectEmbeddedStream?(-1)
    }

    public func selectTrack(_ track: SubtitleTrackOption) {
        selectedTrackID = track.id
        isSubtitlesVisible = true
        liveTextCue = nil
        liveBitmapOverlay = nil
        activePresentation = ActiveSubtitlePresentation()

        switch track.source {
        case .embedded(let streamIndex, _):
            cues = []
            onSelectEmbeddedStream?(streamIndex)
            if track.isKorean {
                isLiveTranslationEnabled = false
            }

        case .externalFile(let url):
            onSelectEmbeddedStream?(-1)
            if let loaded = try? SubtitleParser.loadCues(from: url) {
                if track.isKorean {
                    cues = loaded.map {
                        SubtitleCue(id: $0.id, startTime: $0.startTime, endTime: $0.endTime, originalText: $0.originalText, translatedText: $0.originalText)
                    }
                    isLiveTranslationEnabled = false
                } else {
                    cues = loaded
                }
                updateActiveSubtitle(at: currentPlaybackTime)
            }

        case .onlineDownloaded(_, _, let cachedURL):
            onSelectEmbeddedStream?(-1)
            if let loaded = try? SubtitleParser.loadCues(from: cachedURL) {
                cues = loaded.map {
                    SubtitleCue(id: $0.id, startTime: $0.startTime, endTime: $0.endTime, originalText: $0.originalText, translatedText: track.isKorean ? $0.originalText : nil)
                }
                if track.isKorean { isLiveTranslationEnabled = false }
                updateActiveSubtitle(at: currentPlaybackTime)
            }

        case .translatedCache(_, let cachedURL):
            if let source = currentSource, let (doc, _) = cache.loadTranslatedDocument(for: source) {
                if doc.isComplete {
                    onSelectEmbeddedStream?(-1)
                    cues = doc.cues
                    isCacheComplete = true
                    isLiveTranslationEnabled = false
                    savedTranslatedCueCount = doc.cues.filter { ($0.translatedText ?? "").isEmpty == false }.count
                    savedSubtitleFileURL = cachedURL
                    updateActiveSubtitle(at: currentPlaybackTime)
                } else {
                    loadPartialCacheWithLiveFallback(doc: doc, cachedURL: cachedURL)
                }
            }
        }
    }

    public func loadExternalSubtitleFile(url: URL) {
        do {
            let loaded = try SubtitleParser.loadCues(from: url)
            let sample = loaded.prefix(4).map(\.originalText).joined(separator: " ")
            let isKo = SubtitleParser.containsKorean(sample)
            let track = SubtitleTrackOption(
                id: "external-\(url.path)",
                title: "외부 파일 · \(url.lastPathComponent)",
                language: isKo ? "kor" : "eng",
                isKorean: isKo,
                isEnglish: !isKo,
                source: .externalFile(url: url)
            )
            if !availableTracks.contains(where: { $0.id == track.id }) {
                availableTracks.insert(track, at: 0)
            }
            selectTrack(track)
            statusBanner = "외부 자막 불러옴: \(url.lastPathComponent) (\(loaded.count)줄)"
        } catch {
            statusBanner = "자막 파일 읽기 실패: \(error.localizedDescription)"
        }
    }

    // MARK: - Playback Synchronization

    public func updatePlaybackTime(_ time: TimeInterval) {
        currentPlaybackTime = time
        updateActiveSubtitle(at: time)
    }

    public func refreshActiveSubtitle() {
        updateActiveSubtitle(at: currentPlaybackTime)
    }

    private func updateActiveSubtitle(at time: TimeInterval) {
        guard isSubtitlesVisible else {
            activePresentation = ActiveSubtitlePresentation()
            return
        }

        let adjustedTime = time - settings.subtitleOffsetSeconds

        // Mode A: Cue-based track (External SRT/ASS, Online SRT, or Pre-translated Cache)
        if !cues.isEmpty {
            if let idx = findCueIndex(at: adjustedTime) {
                let cue = cues[idx]
                if let ko = cue.translatedText, !ko.isEmpty {
                    activePresentation = buildPresentation(korean: ko, original: cue.originalText, bitmap: nil)
                    return
                } else if isLiveTranslationEnabled && !SubtitleParser.containsKorean(cue.originalText) {
                    if let cached = liveTranslationCache[cue.originalText] {
                        cues[idx].translatedText = cached
                        activePresentation = buildPresentation(korean: cached, original: cue.originalText, bitmap: nil)
                    } else {
                        let showOrig = settings.subtitleDisplayMode != .translatedOnly
                        activePresentation = ActiveSubtitlePresentation(
                            koreanText: nil,
                            originalText: showOrig ? cue.originalText : nil,
                            bitmapOverlay: nil,
                            isTranslatingLive: showOrig
                        )
                        triggerLiveTextTranslation(text: cue.originalText, cueIndex: idx)
                    }
                    return
                } else {
                    let isAlreadyKo = SubtitleParser.containsKorean(cue.originalText)
                    if !isAlreadyKo && settings.subtitleDisplayMode == .translatedOnly && (isLiveTranslationEnabled || preTranslationProgress.isRunning) {
                        activePresentation = ActiveSubtitlePresentation()
                    } else {
                        activePresentation = ActiveSubtitlePresentation(
                            koreanText: isAlreadyKo ? cue.originalText : nil,
                            originalText: isAlreadyKo ? nil : cue.originalText,
                            bitmapOverlay: nil
                        )
                    }
                    return
                }
            }
            // If cache is partial (live-accumulating) or pre-translation is still running,
            // fall through to Mode B so unwatched timestamps still get live subtitles!
            if !preTranslationProgress.isRunning && !(isLiveTranslationEnabled && !isCacheComplete) {
                activePresentation = ActiveSubtitlePresentation()
                return
            }
        }

        // Mode B: Embedded live text or PGS bitmap subtitle
        if let cue = liveTextCue {
            if adjustedTime >= cue.startTime - 0.15 && adjustedTime <= cue.endTime + 0.15 {
                let ko = cue.translatedText ?? liveTranslationCache[cue.originalText]
                activePresentation = buildPresentation(
                    korean: ko,
                    original: cue.originalText,
                    bitmap: isLiveTranslationEnabled ? nil : liveBitmapOverlay,
                    isTranslating: isLiveTranslationEnabled && ko == nil
                )
                return
            } else if adjustedTime > cue.endTime + 0.25 {
                liveTextCue = nil
            }
        }

        if let bmp = liveBitmapOverlay {
            if adjustedTime >= bmp.startTime - 0.15 && adjustedTime <= bmp.endTime + 0.5 {
                if !isLiveTranslationEnabled {
                    activePresentation = ActiveSubtitlePresentation(bitmapOverlay: bmp)
                }
                return
            } else if adjustedTime > bmp.endTime + 0.5 {
                liveBitmapOverlay = nil
            }
        }

        activePresentation = ActiveSubtitlePresentation()
    }

    private func findCueIndex(at time: TimeInterval) -> Int? {
        // Binary search for cue matching `time`
        var lo = 0
        var hi = cues.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let cue = cues[mid]
            if time < cue.startTime {
                hi = mid - 1
            } else if time > cue.endTime {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    private func buildPresentation(
        korean: String?,
        original: String?,
        bitmap: PGSBitmapOverlay?,
        isTranslating: Bool = false
    ) -> ActiveSubtitlePresentation {
        switch settings.subtitleDisplayMode {
        case .translatedOnly:
            if let korean, !korean.isEmpty {
                return ActiveSubtitlePresentation(koreanText: korean, originalText: nil, bitmapOverlay: nil, isTranslatingLive: false)
            }
            // In Korean-only mode, NEVER flash untranslated English text or English PGS bitmaps while translating!
            if isLiveTranslationEnabled || preTranslationProgress.isRunning {
                return ActiveSubtitlePresentation(koreanText: nil, originalText: nil, bitmapOverlay: nil, isTranslatingLive: false)
            }
            return ActiveSubtitlePresentation(koreanText: nil, originalText: original, bitmapOverlay: bitmap, isTranslatingLive: false)
        case .bilingual:
            let origShown = (original == korean) ? nil : original
            return ActiveSubtitlePresentation(koreanText: korean, originalText: origShown, bitmapOverlay: nil, isTranslatingLive: isTranslating)
        case .originalOnly:
            return ActiveSubtitlePresentation(koreanText: nil, originalText: original, bitmapOverlay: bitmap, isTranslatingLive: false)
        }
    }

    // MARK: - Live Embedded Subtitle Ingestion (Text & Blu-ray PGS)

    public func handleEmbeddedSubtitleText(_ rawText: String, startTime: TimeInterval, endTime: TimeInterval) {
        guard cues.isEmpty || preTranslationProgress.isRunning || (isLiveTranslationEnabled && !isCacheComplete) else { return }
        let cleaned = SubtitleParser.stripFormattingTags(rawText)
        guard !cleaned.isEmpty else { return }

        // If saved Korean subtitle file already has this timestamp, skip re-translation completely!
        if hasSavedTranslatedCue(near: startTime) {
            return
        }

        let isKo = SubtitleParser.containsKorean(cleaned)
        let cachedKo = isKo ? cleaned : liveTranslationCache[cleaned]
        let safeEnd = max(endTime, startTime + 1.0)
        liveTextCue = SubtitleCue(
            startTime: startTime,
            endTime: safeEnd,
            originalText: cleaned,
            translatedText: cachedKo
        )
        liveBitmapOverlay = nil

        if let cachedKo, !isKo {
            recordLiveTranslatedCue(startTime: startTime, endTime: safeEnd, originalText: cleaned, translatedText: cachedKo)
        }
        updateActiveSubtitle(at: currentPlaybackTime)

        if isLiveTranslationEnabled && !isKo && cachedKo == nil {
            triggerLiveTextTranslation(text: cleaned, cueIndex: nil, startTime: startTime, endTime: safeEnd)
        }
    }

    public func handleEmbeddedSubtitleBitmap(_ overlay: PGSBitmapOverlay?, clear: Bool, pts: TimeInterval) {
        guard cues.isEmpty || preTranslationProgress.isRunning || (isLiveTranslationEnabled && !isCacheComplete) else { return }

        if clear || overlay == nil {
            // Tighten the exact end timestamp of the most recently saved live PGS cue!
            if let lastID = lastRecordedLiveCueID,
               let idx = cues.firstIndex(where: { $0.id == lastID }),
               pts > cues[idx].startTime + 0.3 && pts < cues[idx].startTime + 15.0 {
                cues[idx].endTime = pts
                schedulePersistLiveCache()
            }
            lastRecordedLiveCueID = nil
            liveBitmapOverlay = nil
            liveTextCue = nil
            updateActiveSubtitle(at: currentPlaybackTime)
            return
        }

        guard let overlay else { return }
        liveBitmapOverlay = overlay

        // If user doesn't want live translation (e.g. native Korean PGS), render original crisp PGS bitmap directly!
        if !isLiveTranslationEnabled {
            activePresentation = ActiveSubtitlePresentation(bitmapOverlay: overlay)
            return
        }

        // Saved subtitle file already covers this timestamp -> skip OCR & translation completely!
        if hasSavedTranslatedCue(near: overlay.startTime) {
            updateActiveSubtitle(at: currentPlaybackTime)
            return
        }

        // Live PGS OCR -> Real-time Korean Translation -> Auto-Save to Subtitle File!
        let sig = "\(Int(overlay.startTime * 100))-\(Int(overlay.rect.width))x\(Int(overlay.rect.height))"
        guard sig != lastLiveOCRSignature else { return }
        lastLiveOCRSignature = sig

        // In Korean-only mode, keep screen clean until Korean translation is ready (never flash English PGS!)
        let showEnglishBitmap = settings.subtitleDisplayMode != .translatedOnly
        activePresentation = ActiveSubtitlePresentation(
            koreanText: nil,
            originalText: nil,
            bitmapOverlay: showEnglishBitmap ? overlay : nil,
            isTranslatingLive: showEnglishBitmap
        )

        let title = currentMediaTitle
        let config = TranslationConfig(from: settings)
        let history = recentDialogueHistory
        let ocr = ocrEngine
        let translator = translationService
        let cueStart = overlay.startTime
        let cueEnd = max(overlay.endTime, overlay.startTime + 6.0)

        liveTask?.cancel()
        liveTask = Task(priority: .utility) { [weak self] in
            guard let recognized = await ocr.recognizeText(from: overlay.image, languages: ["en-US"], fastMode: true),
                  !Task.isCancelled else {
                return
            }

            let existing: String? = await MainActor.run {
                guard let self else { return nil }
                let cached = self.liveTranslationCache[recognized]
                self.liveTextCue = SubtitleCue(
                    startTime: cueStart,
                    endTime: cueEnd,
                    originalText: recognized,
                    translatedText: cached
                )
                if let cached {
                    self.recordLiveTranslatedCue(
                        startTime: cueStart,
                        endTime: cueEnd,
                        originalText: recognized,
                        translatedText: cached
                    )
                }
                self.updateActiveSubtitle(at: self.currentPlaybackTime)
                return cached
            }

            if existing != nil { return }

            do {
                let translated = try await translator.translateLiveLine(
                    text: recognized,
                    movieTitle: title,
                    recentHistory: history,
                    config: config
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.liveTranslationCache[recognized] = translated
                    self.recentDialogueHistory.append(TranslationContextPair(original: recognized, translated: translated))
                    if self.recentDialogueHistory.count > 12 {
                        self.recentDialogueHistory.removeFirst()
                    }
                    if self.liveTextCue?.originalText == recognized {
                        self.liveTextCue?.translatedText = translated
                    }
                    self.recordLiveTranslatedCue(
                        startTime: cueStart,
                        endTime: cueEnd,
                        originalText: recognized,
                        translatedText: translated
                    )
                    self.updateActiveSubtitle(at: self.currentPlaybackTime)
                }
            } catch {
                await MainActor.run {
                    self?.statusBanner = error.localizedDescription
                }
            }
        }
    }

    private func triggerLiveTextTranslation(
        text: String,
        cueIndex: Int?,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil
    ) {
        let title = currentMediaTitle
        let config = TranslationConfig(from: settings)
        let history = recentDialogueHistory
        let translator = translationService

        liveTask?.cancel()
        liveTask = Task { [weak self] in
            do {
                let translated = try await translator.translateLiveLine(
                    text: text,
                    movieTitle: title,
                    recentHistory: history,
                    config: config
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.liveTranslationCache[text] = translated
                    self.recentDialogueHistory.append(TranslationContextPair(original: text, translated: translated))
                    if self.recentDialogueHistory.count > 12 {
                        self.recentDialogueHistory.removeFirst()
                    }
                    if let idx = cueIndex, idx < self.cues.count, self.cues[idx].originalText == text {
                        self.cues[idx].translatedText = translated
                        self.savedTranslatedCueCount = self.cues.filter { ($0.translatedText ?? "").isEmpty == false }.count
                        self.schedulePersistLiveCache()
                    } else if let s = startTime, let e = endTime {
                        self.recordLiveTranslatedCue(startTime: s, endTime: e, originalText: text, translatedText: translated)
                    }
                    if self.liveTextCue?.originalText == text {
                        self.liveTextCue?.translatedText = translated
                    }
                    self.updateActiveSubtitle(at: self.currentPlaybackTime)
                }
            } catch {
                await MainActor.run {
                    self?.statusBanner = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Full-Track Pre-Translation (Extract + Vision OCR + Context-Aware Batch Translation + Cache)

    public func startPreTranslation(for trackOverride: SubtitleTrackOption? = nil) {
        guard let source = currentSource else { return }
        guard let targetTrack = trackOverride ?? selectedTrack ?? preferredEnglishTrack else {
            preTranslationProgress = TranslationJobProgress(
                phase: .failed("번역할 영문 자막 트랙을 찾지 못했습니다."),
                statusMessage: "번역할 자막 트랙이 없습니다."
            )
            return
        }

        preTranslateTask?.cancel()
        preTranslationProgress = TranslationJobProgress(
            phase: .extractingAndOCR,
            fraction: 0.02,
            statusMessage: targetTrack.isBitmapEmbedded
                ? "블루레이 PGS 자막 추출 및 Apple Vision OCR 진행 중..."
                : "자막 트랙 추출 중..."
        )

        let title = currentMediaTitle
        let config = TranslationConfig(from: settings)
        let keyfile = settings.resolvedAACSKeyFilePath
        let ocr = ocrEngine
        let translator = translationService
        let subtitleCache = cache
        let startPlaybackTime = currentPlaybackTime

        preTranslateTask = Task(priority: .background) { [weak self] in
            do {
                // Streaming PGS pipeline: scan -> Vision OCR -> incremental context-aware batch translation!
                // Keeps RAM flat and makes translated Korean subtitles appear within seconds even on long Blu-ray discs.
                if case .embedded(let streamIndex, let isBitmap) = targetTrack.source, isBitmap {
                    try await self?.runStreamingPGSPreTranslation(
                        source: source,
                        streamIndex: streamIndex,
                        keyfile: keyfile,
                        title: title,
                        config: config,
                        ocr: ocr,
                        translator: translator,
                        subtitleCache: subtitleCache
                    )
                    return
                }

                var extractedCues: [SubtitleCue] = []

                // Step 1: Extract text source cues (external file or embedded text track)
                switch targetTrack.source {
                case .externalFile(let url), .onlineDownloaded(_, _, let url), .translatedCache(_, let url):
                    extractedCues = try SubtitleParser.loadCues(from: url)

                case .embedded(let streamIndex, _):
                    extractedCues = try await Task.detached(priority: .background) {
                        var collected: [SubtitleCue] = []
                        var lastReportTime: CFAbsoluteTime = 0
                        try MediaBridge.extractSubtitleTrack(
                            source: source,
                            keyfilePath: keyfile,
                            streamIndex: streamIndex
                        ) { progress, frame in
                            if Task.isCancelled { return false }
                            if case .subtitleText(let text, let start, let end) = frame {
                                let cleaned = SubtitleParser.stripFormattingTags(text)
                                if !cleaned.isEmpty {
                                    collected.append(SubtitleCue(
                                        startTime: start,
                                        endTime: max(end, start + 1.0),
                                        originalText: cleaned
                                    ))
                                }
                            }
                            let now = CFAbsoluteTimeGetCurrent()
                            if now - lastReportTime >= 0.3 {
                                lastReportTime = now
                                let count = collected.count
                                let p = progress * 0.35
                                Task { @MainActor [weak self] in
                                    self?.preTranslationProgress.fraction = p
                                    self?.preTranslationProgress.extractedCues = count
                                    self?.preTranslationProgress.statusMessage = "내장 자막 추출 중... (\(count)줄)"
                                }
                            }
                            return true
                        }
                        return collected
                    }.value
                }

                guard !Task.isCancelled else { return }
                guard !extractedCues.isEmpty else {
                    await MainActor.run {
                        self?.preTranslationProgress = TranslationJobProgress(
                            phase: .failed("추출된 자막이 없습니다."),
                            statusMessage: "자막 데이터를 찾지 못했습니다."
                        )
                    }
                    return
                }

                // Immediately make extracted cues active so partial translations appear live during playback!
                let initialSnapshot = extractedCues
                await MainActor.run {
                    guard let self else { return }
                    self.onSelectEmbeddedStream?(-1)
                    self.cues = initialSnapshot
                    self.preTranslationProgress = TranslationJobProgress(
                        phase: .translating,
                        fraction: 0.55,
                        statusMessage: "\(config.provider.shortName)로 자연스러운 한국어 번역 중... (0/\(initialSnapshot.count))",
                        extractedCues: initialSnapshot.count,
                        translatedCues: 0,
                        totalCues: initialSnapshot.count
                    )
                }

                // Step 2: Context-preserving batch translation (prioritize current playback position first!)
                let batchSize = (config.provider == .appleOnDevice) ? 40 : 25
                var translatedCues = extractedCues
                let totalCount = translatedCues.count

                let firstCurrentIdx = translatedCues.firstIndex(where: { $0.endTime >= startPlaybackTime }) ?? 0
                let alignedStart = (firstCurrentIdx / batchSize) * batchSize

                var batchStarts: [Int] = []
                var pos = alignedStart
                while pos < totalCount {
                    batchStarts.append(pos)
                    pos += batchSize
                }
                pos = 0
                while pos < alignedStart {
                    batchStarts.append(pos)
                    pos += batchSize
                }

                var translatedTotal = 0
                var prevContext: [TranslationContextPair] = []

                for startIdx in batchStarts {
                    if Task.isCancelled { return }
                    let endIdx = min(startIdx + batchSize, totalCount)
                    let batchLines = (startIdx..<endIdx).map { translatedCues[$0].originalText }
                    let upcomingEnd = min(endIdx + 3, totalCount)
                    let upcoming = (endIdx..<upcomingEnd).map { translatedCues[$0].originalText }

                    if startIdx == 0 {
                        prevContext = []
                    }

                    let translatedBatch = try await translator.translateBatch(
                        lines: batchLines,
                        movieTitle: title,
                        previousContext: prevContext,
                        upcomingContext: upcoming,
                        config: config
                    )

                    for (offset, ko) in translatedBatch.enumerated() {
                        translatedCues[startIdx + offset].translatedText = ko
                    }

                    let ctxStart = max(startIdx, endIdx - 4)
                    prevContext = (ctxStart..<endIdx).map { i in
                        TranslationContextPair(
                            original: translatedCues[i].originalText,
                            translated: translatedCues[i].translatedText ?? translatedCues[i].originalText
                        )
                    }

                    translatedTotal += (endIdx - startIdx)
                    let fraction = 0.55 + (Double(translatedTotal) / Double(totalCount)) * 0.45
                    let snapshot = translatedCues
                    let doneNow = translatedTotal

                    await MainActor.run {
                        guard let self else { return }
                        self.cues = snapshot
                        self.updateActiveSubtitle(at: self.currentPlaybackTime)
                        self.preTranslationProgress = TranslationJobProgress(
                            phase: .translating,
                            fraction: fraction,
                            statusMessage: "\(config.provider.shortName) 번역 중... (\(doneNow)/\(totalCount)줄)",
                            extractedCues: totalCount,
                            translatedCues: doneNow,
                            totalCues: totalCount
                        )
                    }
                }

                // Step 3: Save to persistent cache (complete)
                let savedSRT = try subtitleCache.saveTranslatedCues(
                    translatedCues,
                    for: source,
                    mediaTitle: title,
                    isComplete: true,
                    syncRefined: true
                )

                await MainActor.run {
                    guard let self else { return }
                    self.isCacheComplete = true
                    self.savedSubtitleFileURL = savedSRT
                    self.savedTranslatedCueCount = translatedCues.count
                    self.ensureCachedTrackOptionPresent(url: savedSRT, cueCount: translatedCues.count, isComplete: true)
                    self.selectedTrackID = "cached-translated-ko"
                    self.isLiveTranslationEnabled = false
                    self.cues = translatedCues
                    self.updateActiveSubtitle(at: self.currentPlaybackTime)
                    self.preTranslationProgress = TranslationJobProgress(
                        phase: .completed,
                        fraction: 1.0,
                        statusMessage: "사전 번역 완료! (\(translatedCues.count)줄 캐시 저장됨)",
                        extractedCues: translatedCues.count,
                        translatedCues: translatedCues.count,
                        totalCues: translatedCues.count
                    )
                    self.statusBanner = "한글 사전 번역 완료 (\(translatedCues.count)줄)"
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.preTranslationProgress = TranslationJobProgress(
                        phase: .failed(error.localizedDescription),
                        statusMessage: "번역 실패: \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    public func cancelPreTranslation() {
        preTranslateTask?.cancel()
        preTranslateTask = nil
        preTranslationProgress = TranslationJobProgress(
            phase: .idle,
            fraction: 0,
            statusMessage: "작업이 취소되었습니다."
        )
    }

    /// Extracts audio directly from the current Blu-ray title or file, runs local Apple Silicon
    /// Whisper STT (`whisper-cli`), translates directly (`ja->ko` / `en->ko`), and saves `.ko.srt` permanently!
    public func startAudioToKoreanSubtitleGeneration(audioStreamIndex: Int, audioLanguage: String) {
        guard let source = currentSource else { return }

        preTranslateTask?.cancel()
        let whisperLang = AudioSubtitleGenerator.whisperLanguageCode(from: audioLanguage)
        let langLabel = (whisperLang == "ja") ? "일본어" : (whisperLang == "en" ? "영어" : "원본")

        preTranslationProgress = TranslationJobProgress(
            phase: .extractingAndOCR,
            fraction: 0.01,
            statusMessage: "\(langLabel) 음성 기반 한글 자막 생성 준비 중..."
        )

        let title = currentMediaTitle
        let config = TranslationConfig(from: settings)
        let keyfile = settings.resolvedAACSKeyFilePath
        let generator = audioSubtitleGenerator
        let translator = translationService
        let subtitleCache = cache

        preTranslateTask = Task(priority: .utility) { [weak self] in
            let cachedWavURL = subtitleCache.extractedAudioWAVURL(for: source, audioStreamIndex: audioStreamIndex)
            let cachedRawSRTURL = subtitleCache.whisperRawSRTURL(for: source, audioStreamIndex: audioStreamIndex, language: whisperLang)
            let tmpWavPart = cachedWavURL.appendingPathExtension("part")

            do {
                weak let weakSelf = self
                let transcribedCues: [SubtitleCue]

                // Check if Whisper raw transcription SRT is ALREADY cached -> skip BOTH extraction and Whisper!
                if FileManager.default.fileExists(atPath: cachedRawSRTURL.path),
                   let existingCues = try? SubtitleParser.loadCues(from: cachedRawSRTURL),
                   !existingCues.isEmpty {
                    transcribedCues = existingCues
                    await MainActor.run { [weak self] in
                        self?.preTranslationProgress = TranslationJobProgress(
                            phase: .translating,
                            fraction: 0.70,
                            statusMessage: "기존 Whisper 음성인식 자막(\(existingCues.count)줄) 재사용 · 바로 번역 시작"
                        )
                    }
                } else {
                    // Step 1: Ensure Whisper Metal model (~547MB) is downloaded (one-time)
                    let modelURL = try await generator.ensureModelDownloaded { frac, msg in
                        Task { @MainActor in
                            weakSelf?.preTranslationProgress = TranslationJobProgress(
                                phase: .extractingAndOCR,
                                fraction: frac * 0.15,
                                statusMessage: msg
                            )
                        }
                    }
                    guard !Task.isCancelled else { return }

                    // Step 2: Reuse already-extracted WAV if present on disk, otherwise extract once and save permanently!
                    let existingWavSize = (try? FileManager.default.attributesOfItem(atPath: cachedWavURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    if existingWavSize > 65_536 {
                        await MainActor.run { [weak self] in
                            self?.preTranslationProgress = TranslationJobProgress(
                                phase: .extractingAndOCR,
                                fraction: 0.35,
                                statusMessage: "기존 추출된 \(langLabel) WAV 파일 재사용 중 (추출 생략)..."
                            )
                        }
                    } else {
                        await MainActor.run { [weak self] in
                            self?.preTranslationProgress = TranslationJobProgress(
                                phase: .extractingAndOCR,
                                fraction: 0.16,
                                statusMessage: "\(langLabel) 오디오 트랙 고속 추출 중..."
                            )
                        }

                        try? FileManager.default.createDirectory(at: subtitleCache.audioCacheDirectory, withIntermediateDirectories: true)
                        try? FileManager.default.removeItem(at: tmpWavPart)

                        try await Task.detached(priority: .utility) {
                            var lastReport: CFAbsoluteTime = 0
                            try MediaBridge.extractAudioToWAV(
                                source: source,
                                keyfilePath: keyfile,
                                streamIndex: audioStreamIndex,
                                outputURL: tmpWavPart,
                                maxSeconds: 0
                            ) { progress in
                                if Task.isCancelled { return false }
                                let now = CFAbsoluteTimeGetCurrent()
                                if now - lastReport >= 0.3 {
                                    lastReport = now
                                    Task { @MainActor in
                                        weakSelf?.preTranslationProgress.fraction = 0.16 + progress * 0.19
                                        weakSelf?.preTranslationProgress.statusMessage = String(format: "%@ 오디오 추출 중... %.0f%%", langLabel, progress * 100)
                                    }
                                }
                                return true
                            }
                        }.value

                        try? FileManager.default.removeItem(at: cachedWavURL)
                        try FileManager.default.moveItem(at: tmpWavPart, to: cachedWavURL)
                    }
                    guard !Task.isCancelled else { return }

                    // Step 3: Local Metal-accelerated Whisper transcription -> timed native `.srt`
                    await MainActor.run { [weak self] in
                        self?.preTranslationProgress = TranslationJobProgress(
                            phase: .extractingAndOCR,
                            fraction: 0.36,
                            statusMessage: "Whisper(\(langLabel)) 음성 인식 중... (Apple Silicon GPU)"
                        )
                    }

                    let freshCues = try await generator.transcribeWAV(
                        wavURL: cachedWavURL,
                        languageCode: whisperLang,
                        modelURL: modelURL
                    ) { sttProg in
                        Task { @MainActor in
                            weakSelf?.preTranslationProgress.fraction = 0.36 + sttProg * 0.34
                            weakSelf?.preTranslationProgress.statusMessage = String(format: "Whisper(%@) 음성 인식 중... %.0f%%", langLabel, sttProg * 100)
                        }
                    }
                    guard !Task.isCancelled else { return }

                    // Save raw Whisper SRT cache so future re-translations never need Whisper again!
                    if !freshCues.isEmpty {
                        let rawSRT = SubtitleParser.serializeSRT(freshCues, preferTranslated: false, bilingual: false)
                        try? rawSRT.write(to: cachedRawSRTURL, atomically: true, encoding: .utf8)
                    }
                    transcribedCues = freshCues
                }

                guard !transcribedCues.isEmpty else {
                    await MainActor.run { [weak self] in
                        self?.preTranslationProgress = TranslationJobProgress(
                            phase: .failed("음성에서 대사를 인식하지 못했습니다."),
                            statusMessage: "인식된 음성이 없습니다."
                        )
                    }
                    return
                }

                // If audio was already Korean, save directly without translation!
                if whisperLang == "ko" {
                    let koCues = transcribedCues.map {
                        SubtitleCue(id: $0.id, startTime: $0.startTime, endTime: $0.endTime, originalText: $0.originalText, translatedText: $0.originalText)
                    }
                    let savedSRT = try subtitleCache.saveTranslatedCues(koCues, for: source, mediaTitle: title, isComplete: true, syncRefined: true)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.isCacheComplete = true
                        self.savedSubtitleFileURL = savedSRT
                        self.savedTranslatedCueCount = koCues.count
                        self.ensureCachedTrackOptionPresent(url: savedSRT, cueCount: koCues.count, isComplete: true)
                        self.selectedTrackID = "cached-translated-ko"
                        self.isLiveTranslationEnabled = false
                        self.onSelectEmbeddedStream?(-1)
                        self.cues = koCues
                        self.updateActiveSubtitle(at: self.currentPlaybackTime)
                        self.preTranslationProgress = TranslationJobProgress(
                            phase: .completed,
                            fraction: 1.0,
                            statusMessage: "한국어 음성 자막 생성 완료! (\(koCues.count)줄 저장됨)",
                            extractedCues: koCues.count,
                            translatedCues: koCues.count,
                            totalCues: koCues.count
                        )
                    }
                    return
                }

                // Step 4: Direct `ja->ko` (or `en->ko`) batch translation & permanent `.ko.srt` save!
                let srcLang = (whisperLang == "ja") ? "ja" : "en"
                let batchSize = (config.provider == .appleOnDevice) ? 35 : 25
                var translatedCues = transcribedCues
                var prevContext: [TranslationContextPair] = []
                let totalCount = translatedCues.count

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.onSelectEmbeddedStream?(-1)
                    self.cues = translatedCues
                    self.preTranslationProgress = TranslationJobProgress(
                        phase: .translating,
                        fraction: 0.70,
                        statusMessage: "\(langLabel)→한국어 직번역 중... (0/\(totalCount)줄)",
                        extractedCues: totalCount,
                        translatedCues: 0,
                        totalCues: totalCount
                    )
                }

                var startIdx = 0
                while startIdx < totalCount {
                    if Task.isCancelled { return }
                    let endIdx = min(startIdx + batchSize, totalCount)
                    let batchLines = (startIdx..<endIdx).map { translatedCues[$0].originalText }
                    let upcomingEnd = min(endIdx + 3, totalCount)
                    let upcoming = (endIdx..<upcomingEnd).map { translatedCues[$0].originalText }

                    let translatedBatch = try await translator.translateBatch(
                        lines: batchLines,
                        movieTitle: title,
                        sourceLanguage: srcLang,
                        previousContext: prevContext,
                        upcomingContext: upcoming,
                        config: config
                    )

                    for (offset, ko) in translatedBatch.enumerated() {
                        translatedCues[startIdx + offset].translatedText = ko
                    }

                    let ctxStart = max(startIdx, endIdx - 4)
                    prevContext = (ctxStart..<endIdx).map { i in
                        TranslationContextPair(
                            original: translatedCues[i].originalText,
                            translated: translatedCues[i].translatedText ?? translatedCues[i].originalText
                        )
                    }

                    let snapshot = translatedCues
                    let doneNow = endIdx
                    let frac = 0.70 + (Double(doneNow) / Double(totalCount)) * 0.30
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.cues = snapshot
                        self.updateActiveSubtitle(at: self.currentPlaybackTime)
                        self.preTranslationProgress = TranslationJobProgress(
                            phase: .translating,
                            fraction: frac,
                            statusMessage: "\(langLabel)→한국어 직번역 중... (\(doneNow)/\(totalCount)줄)",
                            extractedCues: totalCount,
                            translatedCues: doneNow,
                            totalCues: totalCount
                        )
                    }
                    startIdx = endIdx
                }

                let savedSRT = try subtitleCache.saveTranslatedCues(
                    translatedCues,
                    for: source,
                    mediaTitle: title,
                    isComplete: true,
                    syncRefined: true
                )
                let finalCues = translatedCues
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isCacheComplete = true
                    self.savedSubtitleFileURL = savedSRT
                    self.savedTranslatedCueCount = finalCues.count
                    self.ensureCachedTrackOptionPresent(url: savedSRT, cueCount: finalCues.count, isComplete: true)
                    self.selectedTrackID = "cached-translated-ko"
                    self.isLiveTranslationEnabled = false
                    self.onSelectEmbeddedStream?(-1)
                    self.cues = finalCues
                    self.updateActiveSubtitle(at: self.currentPlaybackTime)
                    self.preTranslationProgress = TranslationJobProgress(
                        phase: .completed,
                        fraction: 1.0,
                        statusMessage: "\(langLabel) 음성→한글 자막 생성 완료! (\(finalCues.count)줄 영구 저장됨)",
                        extractedCues: finalCues.count,
                        translatedCues: finalCues.count,
                        totalCues: finalCues.count
                    )
                    self.statusBanner = "음성 기반 한글 자막 생성 완료 (\(finalCues.count)줄)"
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.preTranslationProgress = TranslationJobProgress(
                        phase: .failed(error.localizedDescription),
                        statusMessage: "음성 자막 생성 실패: \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    /// Streams PGS bitmaps from disc/file -> immediately runs Apple Vision OCR (releasing each CGImage) ->
    /// translates in context-preserving chunks of 15 lines and publishes them live during playback!
    private nonisolated func runStreamingPGSPreTranslation(
        source: MediaSource,
        streamIndex: Int,
        keyfile: String?,
        title: String,
        config: TranslationConfig,
        ocr: PGSOCREngine,
        translator: TranslationService,
        subtitleCache: SubtitleCache
    ) async throws {
        struct PGSItem: Sendable {
            let overlay: PGSBitmapOverlay
            let endTime: TimeInterval
            let scanProgress: Double
        }

        final class CancelBox: @unchecked Sendable {
            let lock = NSLock()
            var cancelled = false
            func cancel() { lock.lock(); cancelled = true; lock.unlock() }
            var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        }

        let cancelBox = CancelBox()
        let stream = AsyncThrowingStream<PGSItem, Error>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            continuation.onTermination = { _ in
                cancelBox.cancel()
            }

            let producer = Task.detached(priority: .background) { [weak self] in
                var pendingOverlay: PGSBitmapOverlay?
                var lastHeartbeat: CFAbsoluteTime = 0
                do {
                    try MediaBridge.extractSubtitleTrack(
                        source: source,
                        keyfilePath: keyfile,
                        streamIndex: streamIndex
                    ) { progress, frame in
                        if cancelBox.isCancelled || Task.isCancelled { return false }
                        switch frame {
                        case .subtitleBitmap(let overlay, let clear, let pts):
                            if let prev = pendingOverlay {
                                let fixedEnd = max(prev.startTime + 0.5, min(pts, prev.startTime + 10.0))
                                continuation.yield(PGSItem(overlay: prev, endTime: fixedEnd, scanProgress: progress))
                                pendingOverlay = nil
                            }
                            if !clear, let overlay {
                                pendingOverlay = overlay
                            }
                        default:
                            // Heartbeat progress update even across silent scenes
                            let now = CFAbsoluteTimeGetCurrent()
                            if now - lastHeartbeat >= 0.5 {
                                lastHeartbeat = now
                                Task { @MainActor [weak self] in
                                    guard let self, self.preTranslationProgress.isRunning else { return }
                                    self.preTranslationProgress.fraction = max(self.preTranslationProgress.fraction, progress * 0.95)
                                }
                            }
                        }
                        return true
                    }
                    if let prev = pendingOverlay {
                        continuation.yield(PGSItem(overlay: prev, endTime: prev.startTime + 4.0, scanProgress: 1.0))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            _ = producer
        }

        let chunkSize = (config.provider == .appleOnDevice) ? 20 : 15
        var allTranslatedCues: [SubtitleCue] = []
        var pendingOCRCues: [SubtitleCue] = []
        var prevContext: [TranslationContextPair] = []
        var scannedBitmaps = 0
        var lastScanProgress = 0.0
        var lastUIUpdate: CFAbsoluteTime = 0

        func flushPendingChunk() async throws {
            guard !pendingOCRCues.isEmpty else { return }
            let chunk = pendingOCRCues
            pendingOCRCues.removeAll(keepingCapacity: true)

            let lines = chunk.map(\.originalText)
            let translatedBatch = try await translator.translateBatch(
                lines: lines,
                movieTitle: title,
                previousContext: prevContext,
                upcomingContext: [],
                config: config
            )

            var finishedChunk: [SubtitleCue] = []
            finishedChunk.reserveCapacity(chunk.count)
            for (idx, cue) in chunk.enumerated() {
                var updated = cue
                updated.translatedText = idx < translatedBatch.count ? translatedBatch[idx] : cue.originalText
                finishedChunk.append(updated)
            }

            allTranslatedCues.append(contentsOf: finishedChunk)
            prevContext = finishedChunk.suffix(4).map {
                TranslationContextPair(original: $0.originalText, translated: $0.translatedText ?? $0.originalText)
            }

            // Persist incremental cache (partial until full scan completes)
            _ = try? subtitleCache.saveTranslatedCues(
                allTranslatedCues,
                for: source,
                mediaTitle: title,
                isComplete: false
            )

            let snapshot = allTranslatedCues
            let totalDone = snapshot.count
            let prog = min(0.98, max(0.05, lastScanProgress))
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cues = snapshot
                self.updateActiveSubtitle(at: self.currentPlaybackTime)
                self.preTranslationProgress = TranslationJobProgress(
                    phase: .translating,
                    fraction: prog,
                    statusMessage: "\(config.provider.shortName) 실시간 스트리밍 번역 중... (\(totalDone)줄 완료 · \(Int(prog * 100))%)",
                    extractedCues: totalDone,
                    translatedCues: totalDone,
                    totalCues: totalDone
                )
            }
        }

        do {
            for try await item in stream {
                if Task.isCancelled {
                    cancelBox.cancel()
                    return
                }
                scannedBitmaps += 1
                lastScanProgress = item.scanProgress

                if let text = await ocr.recognizeText(from: item.overlay.image, languages: ["en-US"], fastMode: true),
                   !text.isEmpty {
                    if let last = pendingOCRCues.last,
                       last.originalText == text,
                       abs(last.endTime - item.overlay.startTime) < 0.3 {
                        pendingOCRCues[pendingOCRCues.count - 1].endTime = item.endTime
                    } else if let last = allTranslatedCues.last,
                              pendingOCRCues.isEmpty,
                              last.originalText == text,
                              abs(last.endTime - item.overlay.startTime) < 0.3 {
                        allTranslatedCues[allTranslatedCues.count - 1].endTime = item.endTime
                    } else {
                        pendingOCRCues.append(SubtitleCue(
                            startTime: item.overlay.startTime,
                            endTime: item.endTime,
                            originalText: text
                        ))
                    }
                }

                // Gentle yield so VideoToolbox/Metal rendering never stutters
                try? await Task.sleep(for: .milliseconds(4))

                let now = CFAbsoluteTimeGetCurrent()
                if now - lastUIUpdate >= 0.4 {
                    lastUIUpdate = now
                    let bmpCount = scannedBitmaps
                    let translatedCount = allTranslatedCues.count
                    let ocrBuffered = pendingOCRCues.count
                    let prog = max(0.02, lastScanProgress)
                    await MainActor.run { [weak self] in
                        guard let self, self.preTranslationProgress.isRunning else { return }
                        self.preTranslationProgress.fraction = min(0.98, prog)
                        self.preTranslationProgress.extractedCues = translatedCount + ocrBuffered
                        self.preTranslationProgress.translatedCues = translatedCount
                        self.preTranslationProgress.statusMessage = translatedCount > 0
                            ? "PGS OCR·번역 진행 중... (\(translatedCount)줄 번역됨 · 스캔 \(Int(prog * 100))%)"
                            : "PGS OCR 인식 중... (\(bmpCount)프레임 · \(ocrBuffered)줄 대기)"
                    }
                }

                let targetChunkSize = allTranslatedCues.isEmpty ? 6 : chunkSize
                if pendingOCRCues.count >= targetChunkSize {
                    try await flushPendingChunk()
                }
            }

            if Task.isCancelled { return }
            try await flushPendingChunk()

            guard !allTranslatedCues.isEmpty else {
                await MainActor.run { [weak self] in
                    self?.preTranslationProgress = TranslationJobProgress(
                        phase: .failed("추출된 PGS 자막이 없습니다."),
                        statusMessage: "선택한 PGS 트랙에서 텍스트를 인식하지 못했습니다."
                    )
                }
                return
            }

            let savedSRT = try subtitleCache.saveTranslatedCues(
                allTranslatedCues,
                for: source,
                mediaTitle: title,
                isComplete: true
            )
            let finalCues = allTranslatedCues
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isCacheComplete = true
                self.savedSubtitleFileURL = savedSRT
                self.savedTranslatedCueCount = finalCues.count
                self.ensureCachedTrackOptionPresent(url: savedSRT, cueCount: finalCues.count, isComplete: true)
                self.selectedTrackID = "cached-translated-ko"
                self.isLiveTranslationEnabled = false
                self.onSelectEmbeddedStream?(-1)
                self.cues = finalCues
                self.updateActiveSubtitle(at: self.currentPlaybackTime)
                self.preTranslationProgress = TranslationJobProgress(
                    phase: .completed,
                    fraction: 1.0,
                    statusMessage: "사전 번역 완료! (\(finalCues.count)줄 캐시 저장됨)",
                    extractedCues: finalCues.count,
                    translatedCues: finalCues.count,
                    totalCues: finalCues.count
                )
                self.statusBanner = "한글 사전 번역 완료 (\(finalCues.count)줄)"
            }
        } catch {
            cancelBox.cancel()
            throw error
        }
    }

    // MARK: - Online Subtitle Search (OpenSubtitles.com)

    public func defaultOnlineSearchQuery() -> (query: String, year: Int?) {
        OnlineSubtitleService.parseQueryAndYear(from: currentMediaTitle)
    }

    public func searchOnlineSubtitles(
        query: String,
        year: Int? = nil,
        language: String = "ko",
        silent: Bool = false
    ) async {
        if !silent {
            isSearchingOnline = true
            onlineSearchError = nil
        }

        var hash: String?
        if case .file(let path) = currentSource {
            hash = OnlineSubtitleService.computeOpenSubtitlesHash(for: URL(fileURLWithPath: path))
        }

        do {
            let results = try await onlineService.searchSubtitles(
                query: query,
                year: year,
                movieHash: hash,
                languages: [language],
                apiKey: settings.openSubtitlesAPIKey
            )
            self.onlineResults = results
            if !silent {
                self.isSearchingOnline = false
            }
            if silent, !results.isEmpty {
                self.statusBanner = "인터넷에서 한글 자막 \(results.count)개를 찾았습니다. 자막 패널에서 바로 적용할 수 있습니다."
            }
        } catch {
            if !silent {
                self.isSearchingOnline = false
                self.onlineSearchError = error.localizedDescription
            }
        }
    }

    public func downloadAndApplyOnlineSubtitle(_ result: OnlineSubtitleResult) async throws {
        guard let source = currentSource else { return }
        let data = try await onlineService.downloadSubtitle(
            fileID: result.fileID,
            apiKey: settings.openSubtitlesAPIKey,
            username: settings.openSubtitlesUsername,
            password: settings.openSubtitlesPassword
        )

        let destURL = cache.onlineSubtitleURL(for: source, fileID: result.fileID, language: result.language)
        try data.write(to: destURL, options: .atomic)

        let isKo = result.language.lowercased().hasPrefix("ko")
        let track = SubtitleTrackOption(
            id: "online-\(result.fileID)",
            title: "온라인(\(result.language.uppercased())) · \(result.releaseName)",
            language: isKo ? "kor" : result.language,
            isKorean: isKo,
            isEnglish: !isKo,
            source: .onlineDownloaded(fileID: result.fileID, releaseName: result.releaseName, cachedURL: destURL)
        )
        availableTracks.removeAll { $0.id == track.id }
        availableTracks.insert(track, at: 0)
        selectTrack(track)
        statusBanner = "온라인 자막 적용 완료: \(result.releaseName)"
    }

    public func exportCurrentSubtitlesToSRT(url: URL, bilingual: Bool = false) throws {
        guard !cues.isEmpty else { return }
        let content = SubtitleParser.serializeSRT(cues, preferTranslated: true, bilingual: bilingual)
        try content.write(to: url, atomically: true, encoding: .utf8)
        statusBanner = "자막 내보내기 완료: \(url.lastPathComponent)"
    }
}

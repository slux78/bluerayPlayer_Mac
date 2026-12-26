import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Combine

/// Thread-safe shared state between MainActor UI controls and the background decode thread.
private final class DecodeLoopState: @unchecked Sendable {
    let lock = NSLock()
    var session: NativeMediaSession?
    var isStopping: Bool = false
    var isPaused: Bool = false
    var pendingSeekTarget: TimeInterval?
    var pendingAudioStream: Int?
    var pendingSubtitleStream: Int?
    var playbackRate: Double = 1.0
    var generation: UInt64 = 0

    // Fallback wall clock when media has no audio stream
    var wallClockAnchorHostTime: CFAbsoluteTime = 0
    var wallClockAnchorMediaPTS: TimeInterval = 0
    var hasWallClockAnchor: Bool = false

    // Thread-safe macOS 15+ AVSampleBufferVideoRenderer
    weak var videoRenderer: AVSampleBufferVideoRenderer?
}

/// Main native macOS playback engine uniting libbluray, FFmpeg/VideoToolbox,
/// AVSampleBufferDisplayLayer, and AVAudioEngine.
@MainActor
public final class PlaybackEngine: ObservableObject {
    @Published public private(set) var state: PlaybackState = .idle
    @Published public private(set) var currentSource: MediaSource?
    @Published public private(set) var discSummary: BlurayDiscSummary?
    @Published public private(set) var currentTitleSummary: BlurayTitleSummary?
    @Published public private(set) var mediaTitle: String = ""
    @Published public private(set) var duration: TimeInterval = 0.0
    @Published public private(set) var currentTime: TimeInterval = 0.0
    @Published public private(set) var videoSize: CGSize = CGSize(width: 1920, height: 1080)
    @Published public private(set) var fps: Double = 24.0
    @Published public private(set) var audioStreams: [MediaStreamInfo] = []
    @Published public private(set) var subtitleStreams: [MediaStreamInfo] = []
    @Published public private(set) var activeAudioStreamIndex: Int = -1
    @Published public private(set) var activeEmbeddedSubtitleStreamIndex: Int = -1
    @Published public private(set) var detectedDiscs: [DetectedOpticalDisc] = []

    // Blu-ray On-Disc Interactive Menu (HDMV) State
    @Published public private(set) var isMenuMode: Bool = false
    @Published public private(set) var isInteractiveMenuVisible: Bool = false
    @Published public private(set) var isPopupMenuAvailable: Bool = false
    @Published public private(set) var menuOverlayImage: CGImage? = nil
    @Published public private(set) var isHoveringMenuButton: Bool = false

    // Resume-from-last-position Proposal Banner
    @Published public private(set) var pendingResumePrompt: ResumePrompt? = nil

    @Published public var volume: Float = 1.0 {
        didSet { audioEngine.volume = isMuted ? 0.0 : volume }
    }
    @Published public var isMuted: Bool = false {
        didSet { audioEngine.volume = isMuted ? 0.0 : volume }
    }
    @Published public var playbackRate: Double = 1.0 {
        didSet {
            audioEngine.playbackRate = Float(playbackRate)
            loopState.lock.lock()
            loopState.playbackRate = playbackRate
            loopState.lock.unlock()
        }
    }

    public weak var displayLayer: AVSampleBufferDisplayLayer? {
        didSet {
            let renderer = displayLayer?.sampleBufferRenderer
            loopState.lock.lock()
            loopState.videoRenderer = renderer
            loopState.lock.unlock()
        }
    }

    /// Hooks called on MainActor when playback state or live embedded subtitle frames arrive.
    public var onMediaLoaded: ((MediaSource, String, [MediaStreamInfo], TimeInterval) -> Void)?
    public var onPlaybackTimeUpdated: ((TimeInterval) -> Void)?
    public var onEmbeddedSubtitleText: ((String, TimeInterval, TimeInterval) -> Void)?
    public var onEmbeddedSubtitleBitmap: ((PGSBitmapOverlay?, Bool, TimeInterval) -> Void)?

    private let settings: AppSettings
    private let audioEngine = AudioOutputEngine()
    private let decodeQueue = DispatchQueue(label: "com.bluerayplayer.decode", qos: .userInteractive)
    private let loopState = DecodeLoopState()
    private var menuPollTask: Task<Void, Never>?
    private var resumeDismissTask: Task<Void, Never>?
    private var lastProgressSaveHostTime: CFAbsoluteTime = 0

    public init(settings: AppSettings? = nil) {
        self.settings = settings ?? .shared
        refreshDetectedDiscs()
    }

    public func refreshDetectedDiscs() {
        detectedDiscs = DiscDetector.detectMountedBlurayDiscs()
    }

    /// Opens a file, BDMV folder, optical disc volume, or ISO image automatically.
    public func openURL(_ url: URL, preferredTitleIndex: Int? = nil) {
        let path = url.path
        if DiscDetector.isBlurayPath(path) {
            openBluray(path: path, titleIndex: preferredTitleIndex)
        } else {
            openFile(path: path)
        }
    }

    /// Opens a Blu-ray disc / BDMV folder / ISO in real on-disc Interactive Menu mode (HDMV).
    /// Falls back automatically to main title playback if the disc does not support on-disc menus.
    public func openBlurayMenu(path: String) {
        stopPlayback(keepIdle: false)
        let normalized = DiscDetector.normalizedBlurayRootPath(path)
        state = .loading("블루레이 원본 메뉴 불러오는 중...")
        let keyfile = settings.resolvedAACSKeyFilePath
        let hwDecode = settings.enableHardwareDecode

        Task.detached(priority: .userInitiated) {
            do {
                let summary = try MediaBridge.inspectBlurayDisc(path: normalized, keyfilePath: keyfile)
                let source = MediaSource.bluray(path: normalized, titleIndex: summary.mainTitleIndex)
                do {
                    let session = try NativeMediaSession(
                        source: source,
                        keyfilePath: keyfile,
                        enableHardwareDecode: hwDecode,
                        menuMode: true
                    )
                    await MainActor.run {
                        self.discSummary = summary
                        self.currentTitleSummary = nil
                        self.startSession(session, source: source, title: summary.effectiveName, preferredAudioLanguage: nil)
                    }
                } catch {
                    // Fallback to direct main title if disc menu is unsupported (e.g., BD-J without JVM)
                    let session = try NativeMediaSession(
                        source: source,
                        keyfilePath: keyfile,
                        enableHardwareDecode: hwDecode,
                        menuMode: false
                    )
                    await MainActor.run {
                        self.discSummary = summary
                        self.currentTitleSummary = summary.titles.first(where: { $0.index == summary.mainTitleIndex })
                        self.startSession(session, source: source, title: summary.effectiveName, preferredAudioLanguage: self.settings.preferredAudioLanguage)
                    }
                }
            } catch {
                await MainActor.run {
                    self.state = .error(error.localizedDescription)
                }
            }
        }
    }

    public func openBluray(
        path: String,
        titleIndex: Int? = nil,
        startTime: TimeInterval? = nil,
        preferredAudioLanguage: String? = nil
    ) {
        stopPlayback(keepIdle: false)
        let normalized = DiscDetector.normalizedBlurayRootPath(path)
        state = .loading("블루레이 디스크 분석 중...")
        let keyfile = settings.resolvedAACSKeyFilePath
        let hwDecode = settings.enableHardwareDecode
        let audioPref = preferredAudioLanguage ?? settings.preferredAudioLanguage

        Task.detached(priority: .userInitiated) {
            do {
                let summary = try MediaBridge.inspectBlurayDisc(path: normalized, keyfilePath: keyfile)
                let chosenTitle = titleIndex ?? summary.mainTitleIndex
                let source = MediaSource.bluray(path: normalized, titleIndex: chosenTitle)
                let session = try NativeMediaSession(
                    source: source,
                    keyfilePath: keyfile,
                    enableHardwareDecode: hwDecode,
                    menuMode: false
                )

                await MainActor.run {
                    self.discSummary = summary
                    self.currentTitleSummary = summary.titles.first(where: { $0.index == chosenTitle })
                    self.startSession(
                        session,
                        source: source,
                        title: summary.effectiveName,
                        preferredAudioLanguage: audioPref,
                        explicitStartTime: startTime
                    )
                    if let startTime, startTime > 0.5 {
                        self.seek(to: startTime)
                    }
                }
            } catch {
                await MainActor.run {
                    self.state = .error(error.localizedDescription)
                }
            }
        }
    }

    public func selectBlurayTitle(_ titleIndex: Int, startTime: TimeInterval? = nil, preferredAudioLanguage: String? = nil) {
        guard let summary = discSummary else { return }
        if currentTitleSummary?.index == titleIndex, let startTime, state.isActive, !isMenuMode {
            seek(to: startTime)
            return
        }
        openBluray(path: summary.path, titleIndex: titleIndex, startTime: startTime, preferredAudioLanguage: preferredAudioLanguage)
    }

    // MARK: - Blu-ray Interactive Menu Controls

    public func sendMenuKey(_ key: BlurayMenuKey) {
        loopState.lock.lock()
        let activeSession = loopState.session
        loopState.lock.unlock()
        guard let activeSession, activeSession.isMenuMode else { return }
        Task.detached(priority: .userInitiated) {
            activeSession.sendMenuKey(key)
        }
    }

    public func handleMenuMouseMove(x: Int, y: Int) {
        loopState.lock.lock()
        let activeSession = loopState.session
        loopState.lock.unlock()
        guard let activeSession, activeSession.isMenuMode else { return }
        let overButton = activeSession.menuMouseMove(x: x, y: y)
        if isHoveringMenuButton != overButton {
            isHoveringMenuButton = overButton
        }
    }

    public func handleMenuMouseClick(x: Int, y: Int) {
        loopState.lock.lock()
        let activeSession = loopState.session
        loopState.lock.unlock()
        guard let activeSession, activeSession.isMenuMode else { return }
        Task.detached(priority: .userInitiated) {
            activeSession.menuMouseClick(x: x, y: y)
        }
    }

    public func openTopMenu() {
        loopState.lock.lock()
        let activeSession = loopState.session
        loopState.lock.unlock()
        if let activeSession, activeSession.isMenuMode {
            Task.detached(priority: .userInitiated) {
                activeSession.callTopMenu()
            }
        } else if let disc = discSummary {
            openBlurayMenu(path: disc.path)
        }
    }

    public func togglePopupMenu() {
        sendMenuKey(.popup)
    }

    public func openFile(path: String, startTime: TimeInterval? = nil) {
        stopPlayback(keepIdle: false)
        let url = URL(fileURLWithPath: path)
        let displayTitle = url.deletingPathExtension().lastPathComponent
        state = .loading("\(displayTitle) 여는 중...")
        let hwDecode = settings.enableHardwareDecode

        Task.detached(priority: .userInitiated) {
            do {
                let source = MediaSource.file(path: path)
                let session = try NativeMediaSession(
                    source: source,
                    keyfilePath: nil,
                    enableHardwareDecode: hwDecode
                )
                await MainActor.run {
                    self.discSummary = nil
                    self.currentTitleSummary = nil
                    self.startSession(
                        session,
                        source: source,
                        title: displayTitle,
                        preferredAudioLanguage: self.settings.preferredAudioLanguage,
                        explicitStartTime: startTime
                    )
                    if let startTime, startTime > 0.5 {
                        self.seek(to: startTime)
                    }
                }
            } catch {
                await MainActor.run {
                    self.state = .error(error.localizedDescription)
                }
            }
        }
    }

    private func startSession(
        _ newSession: NativeMediaSession,
        source: MediaSource,
        title: String,
        preferredAudioLanguage: String?,
        explicitStartTime: TimeInterval? = nil
    ) {
        self.currentSource = source
        self.mediaTitle = title
        self.duration = newSession.duration
        self.currentTime = 0.0
        self.fps = newSession.fps
        self.isMenuMode = newSession.isMenuMode
        self.isInteractiveMenuVisible = newSession.isMenuVisible
        self.isPopupMenuAvailable = newSession.isPopupAvailable
        self.menuOverlayImage = nil
        self.isHoveringMenuButton = false
        if newSession.videoWidth > 0 && newSession.videoHeight > 0 {
            self.videoSize = CGSize(width: newSession.videoWidth, height: newSession.videoHeight)
        }
        self.audioStreams = newSession.streams.filter { $0.kind == .audio }
        self.subtitleStreams = newSession.streams.filter { $0.kind == .subtitleText || $0.kind == .subtitleBitmap }

        // Apply preferred audio language if specified (e.g. "jpn", "kor", "eng")
        if let pref = preferredAudioLanguage, pref != "auto", !pref.isEmpty,
           let matchedAudio = self.audioStreams.first(where: { $0.language.lowercased().hasPrefix(pref.lowercased()) }) {
            _ = newSession.selectAudioStream(matchedAudio.streamIndex)
        }
        self.activeAudioStreamIndex = newSession.activeAudioStreamIndex
        self.activeEmbeddedSubtitleStreamIndex = newSession.activeSubtitleStreamIndex

        settings.recordRecent(
            path: source.path,
            title: title,
            isBluray: source.isBluray,
            titleIndex: {
                if case .bluray(_, let idx) = source { return idx }
                return 0
            }()
        )

        loopState.lock.lock()
        loopState.session = newSession
        loopState.isStopping = false
        loopState.isPaused = false
        loopState.pendingSeekTarget = nil
        loopState.pendingAudioStream = nil
        loopState.pendingSubtitleStream = nil
        loopState.hasWallClockAnchor = false
        loopState.generation &+= 1
        let gen = loopState.generation
        loopState.lock.unlock()

        audioEngine.volume = isMuted ? 0.0 : volume
        audioEngine.playbackRate = Float(playbackRate)
        audioEngine.flush(newBasePTS: 0.0)
        audioEngine.startIfNeeded()

        flushRenderer(removeImage: true)
        state = .playing
        lastProgressSaveHostTime = CFAbsoluteTimeGetCurrent()
        dismissResumePrompt()

        if !newSession.isMenuMode || !newSession.isMenuVisible {
            onMediaLoaded?(source, title, subtitleStreams, duration)
            proposeResumeIfAvailable(for: source, title: title, explicitStartTime: explicitStartTime)
        }

        // Start 30Hz HDMV IG overlay polling when in Blu-ray interactive menu mode
        menuPollTask?.cancel()
        if newSession.isMenuMode {
            menuPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(33))
                    guard let self, !Task.isCancelled else { break }
                    if let (img, visible) = newSession.pollMenuOverlay() {
                        self.menuOverlayImage = visible ? img : nil
                    }
                    let menuVis = newSession.isMenuVisible
                    if self.isInteractiveMenuVisible != menuVis {
                        let wasMenu = self.isInteractiveMenuVisible
                        self.isInteractiveMenuVisible = menuVis
                        // When exiting interactive Blu-ray menu into an episode/movie, ensure SubtitleManager & resume prompt are active!
                        if wasMenu && !menuVis,
                           let src = self.currentSource {
                            if !self.subtitleStreams.isEmpty {
                                self.onMediaLoaded?(src, self.mediaTitle, self.subtitleStreams, self.duration)
                            }
                            if self.pendingResumePrompt == nil && self.currentTime < 15.0 {
                                self.proposeResumeIfAvailable(for: src, title: self.mediaTitle, explicitStartTime: nil)
                            }
                        }
                    }
                    let popupAvail = newSession.isPopupAvailable
                    if self.isPopupMenuAvailable != popupAvail {
                        self.isPopupMenuAvailable = popupAvail
                    }
                }
            }
        }

        let sharedLoopState = self.loopState
        let sharedAudio = self.audioEngine
        decodeQueue.async { [weak self] in
            Self.runDecodeLoop(
                engine: self,
                generation: gen,
                session: newSession,
                loopState: sharedLoopState,
                audioEngine: sharedAudio
            )
        }
    }

    private func handleNavPlaylistChanged(session: NativeMediaSession) {
        // Persist progress of the previous playlist/episode before switching!
        saveCurrentProgressNow()

        session.refreshMetadata()
        self.duration = session.duration
        self.currentTime = 0.0
        self.fps = session.fps
        if session.videoWidth > 0 && session.videoHeight > 0 {
            self.videoSize = CGSize(width: session.videoWidth, height: session.videoHeight)
        }
        self.audioStreams = session.streams.filter { $0.kind == .audio }
        self.subtitleStreams = session.streams.filter { $0.kind == .subtitleText || $0.kind == .subtitleBitmap }
        self.activeAudioStreamIndex = session.activeAudioStreamIndex
        self.activeEmbeddedSubtitleStreamIndex = session.activeSubtitleStreamIndex
        dismissResumePrompt()

        let playlistID = session.currentPlaylist
        if let summary = discSummary {
            if let matchedTitle = summary.titles.first(where: { Int($0.playlist) == playlistID }) {
                self.currentTitleSummary = matchedTitle
                let newSource = MediaSource.bluray(path: summary.path, titleIndex: matchedTitle.index)
                self.currentSource = newSource
                settings.recordRecent(
                    path: summary.path,
                    title: summary.effectiveName,
                    isBluray: true,
                    titleIndex: matchedTitle.index
                )
                // Trigger SubtitleManager & resume proposal whenever entering a real episode/feature (>60s)
                if matchedTitle.duration > 60.0 || (!session.isMenuVisible && !subtitleStreams.isEmpty) {
                    onMediaLoaded?(newSource, summary.effectiveName, subtitleStreams, duration)
                    proposeResumeIfAvailable(for: newSource, title: summary.effectiveName, explicitStartTime: nil)
                }
            } else if playlistID >= 0 {
                let newSource = MediaSource.bluray(path: summary.path, titleIndex: playlistID)
                self.currentSource = newSource
                if duration > 60.0 || (!session.isMenuVisible && !subtitleStreams.isEmpty) {
                    onMediaLoaded?(newSource, summary.effectiveName, subtitleStreams, duration)
                    proposeResumeIfAvailable(for: newSource, title: summary.effectiveName, explicitStartTime: nil)
                }
            }
        }
    }

    // MARK: - Resume-from-Last-Stop Tracking & Proposals

    public func saveCurrentProgressNow() {
        guard let source = currentSource,
              !isInteractiveMenuVisible,
              state.isActive,
              duration >= 30.0 else {
            return
        }
        lastProgressSaveHostTime = CFAbsoluteTimeGetCurrent()
        if state == .ended {
            settings.clearResumePoint(for: source)
        } else {
            settings.saveResumePosition(currentTime, duration: duration, for: source, mediaTitle: mediaTitle)
        }
    }

    private func proposeResumeIfAvailable(
        for source: MediaSource,
        title: String,
        explicitStartTime: TimeInterval?
    ) {
        if let explicit = explicitStartTime, explicit > 0.5 {
            return
        }
        guard !isInteractiveMenuVisible,
              let saved = settings.resumePoint(for: source) else {
            return
        }
        resumeDismissTask?.cancel()
        pendingResumePrompt = ResumePrompt(
            source: source,
            title: title,
            position: saved.position,
            duration: max(duration, saved.duration)
        )
        resumeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.pendingResumePrompt = nil
        }
    }

    public func acceptResumePrompt() {
        guard let prompt = pendingResumePrompt else { return }
        dismissResumePrompt()
        seek(to: prompt.position)
    }

    public func dismissResumePrompt() {
        resumeDismissTask?.cancel()
        resumeDismissTask = nil
        pendingResumePrompt = nil
    }

    public func togglePlayPause() {
        switch state {
        case .playing:
            pause()
        case .paused:
            play()
        case .ended:
            seek(to: 0)
            play()
        default:
            break
        }
    }

    public func play() {
        guard state == .paused || state == .ended else { return }
        loopState.lock.lock()
        loopState.isPaused = false
        loopState.hasWallClockAnchor = false
        loopState.lock.unlock()
        audioEngine.resume()
        state = .playing
    }

    public func pause() {
        guard state == .playing else { return }
        loopState.lock.lock()
        loopState.isPaused = true
        loopState.lock.unlock()
        audioEngine.pause()
        state = .paused
        saveCurrentProgressNow()
    }

    public func seek(to seconds: TimeInterval) {
        let clamped = max(0.0, duration > 0 ? min(seconds, duration) : seconds)
        dismissResumePrompt()
        currentTime = clamped
        loopState.lock.lock()
        loopState.pendingSeekTarget = clamped
        loopState.hasWallClockAnchor = false
        loopState.lock.unlock()
        onPlaybackTimeUpdated?(clamped)
        saveCurrentProgressNow()
    }

    public func seekRelative(_ delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    public func jumpToChapter(_ chapter: ChapterMark) {
        seek(to: chapter.startTime)
    }

    public func nextChapter() {
        guard let chapters = currentTitleSummary?.chapters, !chapters.isEmpty else {
            seekRelative(30)
            return
        }
        if let next = chapters.first(where: { $0.startTime > currentTime + 1.0 }) {
            jumpToChapter(next)
        }
    }

    public func previousChapter() {
        guard let chapters = currentTitleSummary?.chapters, !chapters.isEmpty else {
            seekRelative(-15)
            return
        }
        let previous = chapters.last(where: { $0.startTime < currentTime - 3.0 }) ?? chapters.first!
        jumpToChapter(previous)
    }

    /// Lock-free on MainActor: queues stream switch for the decode thread.
    public func selectAudioStream(_ streamIndex: Int) {
        activeAudioStreamIndex = streamIndex
        loopState.lock.lock()
        loopState.pendingAudioStream = streamIndex
        loopState.lock.unlock()
    }

    /// Lock-free on MainActor: queues subtitle stream switch for the decode thread.
    public func selectEmbeddedSubtitleStream(_ streamIndex: Int) {
        activeEmbeddedSubtitleStreamIndex = streamIndex
        loopState.lock.lock()
        loopState.pendingSubtitleStream = streamIndex
        loopState.lock.unlock()
    }

    public func stopPlayback(keepIdle: Bool = true) {
        saveCurrentProgressNow()
        dismissResumePrompt()
        menuPollTask?.cancel()
        menuPollTask = nil

        loopState.lock.lock()
        loopState.isStopping = true
        loopState.isPaused = false
        loopState.generation &+= 1
        let oldSession = loopState.session
        loopState.session = nil
        loopState.lock.unlock()

        oldSession?.requestStop()
        audioEngine.stop()
        flushRenderer(removeImage: true)

        if let oldSession {
            decodeQueue.async {
                oldSession.close()
            }
        }

        isMenuMode = false
        isInteractiveMenuVisible = false
        isPopupMenuAvailable = false
        menuOverlayImage = nil
        isHoveringMenuButton = false

        if keepIdle {
            state = .idle
            currentSource = nil
            currentTime = 0
            duration = 0
            audioStreams = []
            subtitleStreams = []
            discSummary = nil
            currentTitleSummary = nil
        }
    }

    private func flushRenderer(removeImage: Bool) {
        Self.flushVideoRenderer(loopState: loopState, removeImage: removeImage)
    }

    // MARK: - Decode & Presentation Loop (Background Thread)

    private nonisolated static func runDecodeLoop(
        engine: PlaybackEngine?,
        generation: UInt64,
        session: NativeMediaSession,
        loopState: DecodeLoopState,
        audioEngine: AudioOutputEngine
    ) {
        var lastUIReportTime: CFAbsoluteTime = 0
        var hasAudio = session.activeAudioStreamIndex >= 0
        var backpressureWaitStart: CFAbsoluteTime? = nil

        while true {
            loopState.lock.lock()
            let stopped = loopState.isStopping || loopState.generation != generation
            let paused = loopState.isPaused
            let seekTarget = loopState.pendingSeekTarget
            let nextAudio = loopState.pendingAudioStream
            let nextSub = loopState.pendingSubtitleStream
            loopState.pendingSeekTarget = nil
            loopState.pendingAudioStream = nil
            loopState.pendingSubtitleStream = nil
            let rate = loopState.playbackRate
            loopState.lock.unlock()

            if stopped {
                break
            }

            if let audioIdx = nextAudio {
                if session.selectAudioStream(audioIdx) {
                    hasAudio = audioIdx >= 0
                    audioEngine.flush(newBasePTS: audioEngine.currentMediaTime() ?? 0)
                }
            }

            if let subIdx = nextSub {
                _ = session.selectSubtitleStream(subIdx)
            }

            if let target = seekTarget {
                _ = session.seek(to: target)
                audioEngine.flush(newBasePTS: target)
                flushVideoRenderer(loopState: loopState, removeImage: false)
                loopState.lock.lock()
                loopState.hasWallClockAnchor = false
                loopState.lock.unlock()
                backpressureWaitStart = nil
            }

            if paused {
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }

            // Time-based audio backpressure (max 1.5s buffered) with anti-stall recovery guard
            if hasAudio && audioEngine.queuedDurationSeconds > 1.5 {
                audioEngine.ensureRunningIfUnpaused()
                let now = CFAbsoluteTimeGetCurrent()
                if let start = backpressureWaitStart {
                    if now - start > 1.2 {
                        // Audio player stalled; flush audio node so video never deadlocks
                        audioEngine.flush(newBasePTS: audioEngine.currentMediaTime() ?? 0)
                        backpressureWaitStart = nil
                    } else {
                        Thread.sleep(forTimeInterval: 0.008)
                        continue
                    }
                } else {
                    backpressureWaitStart = now
                    Thread.sleep(forTimeInterval: 0.008)
                    continue
                }
            } else {
                backpressureWaitStart = nil
            }

            let frame = session.readNextFrame()
            switch frame {
            case .audio(let samples, let frameCount, let channels, _, let pts, _):
                hasAudio = true
                audioEngine.enqueueInterleavedFloat(
                    samples: samples,
                    frameCount: frameCount,
                    channels: channels,
                    pts: pts
                )

            case .video(let pixelBuffer, let pts, _, _, _):
                paceVideoFrame(
                    pts: pts,
                    rate: rate,
                    hasAudio: hasAudio,
                    generation: generation,
                    loopState: loopState,
                    audioEngine: audioEngine
                )

                loopState.lock.lock()
                let aborted = loopState.isStopping || loopState.generation != generation || loopState.pendingSeekTarget != nil
                loopState.lock.unlock()
                if aborted { continue }

                enqueuePixelBuffer(pixelBuffer, loopState: loopState)

                let now = CFAbsoluteTimeGetCurrent()
                if now - lastUIReportTime >= 0.12 {
                    lastUIReportTime = now
                    let reportTime = audioEngine.currentMediaTime() ?? pts
                    Task { @MainActor [weak engine] in
                        guard let engine, engine.state == .playing else { return }
                        engine.currentTime = reportTime
                        engine.onPlaybackTimeUpdated?(reportTime)
                        if CFAbsoluteTimeGetCurrent() - engine.lastProgressSaveHostTime >= 5.0 {
                            engine.saveCurrentProgressNow()
                        }
                    }
                }

            case .subtitleText(let text, let startTime, let endTime):
                Task { @MainActor [weak engine] in
                    engine?.onEmbeddedSubtitleText?(text, startTime, endTime)
                }

            case .subtitleBitmap(let overlay, let clear, let pts):
                Task { @MainActor [weak engine] in
                    engine?.onEmbeddedSubtitleBitmap?(overlay, clear, pts)
                }

            case .playlistChanged:
                audioEngine.flush(newBasePTS: 0.0)
                flushVideoRenderer(loopState: loopState, removeImage: false)
                loopState.lock.lock()
                loopState.hasWallClockAnchor = false
                loopState.lock.unlock()
                hasAudio = session.activeAudioStreamIndex >= 0
                Task { @MainActor [weak engine] in
                    engine?.handleNavPlaylistChanged(session: session)
                }

            case .eof:
                Task { @MainActor [weak engine] in
                    guard let engine else { return }
                    if engine.state == .playing {
                        engine.state = .ended
                        engine.saveCurrentProgressNow()
                    }
                }
                return

            case .error:
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    private nonisolated static func paceVideoFrame(
        pts: TimeInterval,
        rate: Double,
        hasAudio: Bool,
        generation: UInt64,
        loopState: DecodeLoopState,
        audioEngine: AudioOutputEngine
    ) {
        let effectiveRate = max(0.5, min(2.0, rate))
        let clockTime: TimeInterval

        if hasAudio, let audioNow = audioEngine.currentMediaTime() {
            clockTime = audioNow
        } else {
            let hostNow = CFAbsoluteTimeGetCurrent()
            loopState.lock.lock()
            if !loopState.hasWallClockAnchor {
                loopState.wallClockAnchorHostTime = hostNow
                loopState.wallClockAnchorMediaPTS = pts
                loopState.hasWallClockAnchor = true
            }
            let elapsed = (hostNow - loopState.wallClockAnchorHostTime) * effectiveRate
            clockTime = loopState.wallClockAnchorMediaPTS + elapsed
            loopState.lock.unlock()
        }

        var delay = (pts - clockTime) / effectiveRate
        if delay > 0.5 {
            delay = min(delay, 0.06)
        }
        if delay > 0.001 {
            let targetHost = CFAbsoluteTimeGetCurrent() + delay
            while true {
                let remaining = targetHost - CFAbsoluteTimeGetCurrent()
                if remaining <= 0.0005 { break }
                loopState.lock.lock()
                let interrupt = loopState.isStopping || loopState.isPaused || loopState.pendingSeekTarget != nil || loopState.generation != generation
                loopState.lock.unlock()
                if interrupt { break }
                Thread.sleep(forTimeInterval: min(remaining, 0.003))
            }
        }
    }

    private nonisolated static func enqueuePixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        loopState: DecodeLoopState
    ) {
        loopState.lock.lock()
        let renderer = loopState.videoRenderer
        loopState.lock.unlock()
        guard let renderer else { return }

        var formatDesc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard status == noErr, let formatDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        renderer.enqueue(sampleBuffer)
    }

    private nonisolated static func flushVideoRenderer(loopState: DecodeLoopState, removeImage: Bool) {
        loopState.lock.lock()
        let renderer = loopState.videoRenderer
        loopState.lock.unlock()
        guard let renderer else { return }
        if removeImage {
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            renderer.flush()
        }
    }
}

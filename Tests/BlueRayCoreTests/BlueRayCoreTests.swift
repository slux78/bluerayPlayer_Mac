import XCTest
import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Translation
@testable import BlueRayCore

final class BlueRayCoreTests: XCTestCase {

    // MARK: - Subtitle Parsing & Serialization

    func testSRTParsingAndSerialization() {
        let sample = """
        1
        00:00:01,500 --> 00:00:04,250
        <i>Hello there!</i>
        How are you doing?

        2
        00:00:05,000 --> 00:00:08,000
        We're gonna need a bigger boat.
        """

        let cues = SubtitleParser.parseSRT(sample)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].startTime, 1.5, accuracy: 0.01)
        XCTAssertEqual(cues[0].endTime, 4.25, accuracy: 0.01)
        XCTAssertEqual(cues[0].originalText, "Hello there!\nHow are you doing?")
        XCTAssertEqual(cues[1].originalText, "We're gonna need a bigger boat.")

        var translated = cues
        translated[0].translatedText = "안녕!\n잘 지내고 있어?"
        translated[1].translatedText = "더 큰 배가 필요하겠는데."

        let exported = SubtitleParser.serializeSRT(translated, preferTranslated: true, bilingual: false)
        XCTAssertTrue(exported.contains("00:00:01,500 --> 00:00:04,250"))
        XCTAssertTrue(exported.contains("더 큰 배가 필요하겠는데."))
    }

    func testASSParsingStripsOverrideTags() {
        let ass = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:01:02.50,0:01:05.75,Default,,0,0,0,,{\\an8\\i1}First line\\NSecond line
        """
        let cues = SubtitleParser.parseASS(ass)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].startTime, 62.5, accuracy: 0.01)
        XCTAssertEqual(cues[0].endTime, 65.75, accuracy: 0.01)
        XCTAssertEqual(cues[0].originalText, "First line\nSecond line")
    }

    func testSAMIParsingKoreanEncoding() {
        let smi = """
        <SAMI><BODY>
        <SYNC Start=1000><P Class=KRCC>안녕하세요!<br>반갑습니다.
        <SYNC Start=4000><P Class=KRCC>&nbsp;
        </BODY></SAMI>
        """
        let cp949Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.dosKorean.rawValue)
        ))
        let encodedData = smi.data(using: cp949Encoding)!
        let decoded = SubtitleParser.decodeText(data: encodedData)
        let cues = SubtitleParser.parseSAMI(decoded)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].originalText, "안녕하세요!\n반갑습니다.")
        XCTAssertEqual(cues[0].startTime, 1.0, accuracy: 0.01)
        XCTAssertEqual(cues[0].endTime, 4.0, accuracy: 0.01)
        XCTAssertTrue(SubtitleParser.containsKorean(cues[0].originalText))
    }

    // MARK: - OpenSubtitles Query Cleanup & Hash

    func testOnlineQueryAndYearParsing() {
        let parsed = OnlineSubtitleService.parseQueryAndYear(from: "THE_DARK_KNIGHT_2008_1080P_BLURAY_REMUX")
        XCTAssertEqual(parsed.query, "THE DARK KNIGHT")
        XCTAssertEqual(parsed.year, 2008)

        let parsed2 = OnlineSubtitleService.parseQueryAndYear(from: "Interstellar.2014.2160p.UHD.BluRay.x265")
        XCTAssertEqual(parsed2.query, "Interstellar")
        XCTAssertEqual(parsed2.year, 2014)
    }

    func testOpenSubtitlesHashCalculation() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("osdb_test_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Create deterministic 200KB file filled with zeros -> hash == fileSize in hex
        let data = Data(repeating: 0, count: 200_000)
        try data.write(to: tmp)
        let hash = OnlineSubtitleService.computeOpenSubtitlesHash(for: tmp)
        XCTAssertEqual(hash, String(format: "%016llx", UInt64(200_000)))
    }

    // MARK: - Apple Vision PGS Subtitle OCR Test

    func testAppleVisionPGSOCR() async throws {
        let image = try XCTUnwrap(renderSyntheticPGSBitmap(text: "We need a bigger boat."))
        let ocr = PGSOCREngine()
        let recognized = await ocr.recognizeText(from: image, languages: ["en-US"], fastMode: false)
        let text = try XCTUnwrap(recognized)
        XCTAssertTrue(text.lowercased().contains("bigger boat"), "Unexpected OCR result: \(text)")
    }

    // MARK: - Translation Service Prompt & Structured JSON Parsing

    func testStructuredTranslationJSONParsing() throws {
        let fenced = """
        ```json
        {"translations": [{"id": 0, "ko": "더 큰 배가 필요하겠어."}, {"id": 1, "ko": "서둘러!"}]}
        ```
        """
        let parsed = try TranslationService.parseStructuredTranslations(from: fenced, expectedCount: 2)
        XCTAssertEqual(parsed, ["더 큰 배가 필요하겠어.", "서둘러!"])
    }

    func testGeminiBatchTranslationMocked() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockTranslationURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)

        MockTranslationURLProtocol.handler = { request in
            let urlStr = request.url?.absoluteString ?? ""
            XCTAssertTrue(urlStr.contains("generativelanguage.googleapis.com"), "AQ. keys must target generativelanguage.googleapis.com first")
            XCTAssertFalse(urlStr.contains("?key="), "API key should be sent via x-goog-api-key header, not URL query parameter")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "AQ.test-2026-key")
            let payload: [String: Any] = [
                "candidates": [
                    [
                        "content": [
                            "parts": [
                                ["text": "{\"translations\": [{\"id\": 0, \"ko\": \"어서 와, 기다리고 있었어.\"}]}"]
                            ]
                        ]
                    ]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let service = TranslationService(session: mockSession)
        let config = TranslationConfig(provider: .gemini, geminiAPIKey: "AQ.test-2026-key", geminiModel: "gemini-2.5-flash")
        let result = try await service.translateBatch(
            lines: ["Welcome, I've been waiting for you."],
            movieTitle: "Test Movie",
            config: config
        )
        XCTAssertEqual(result, ["어서 와, 기다리고 있었어."])
    }

    @MainActor
    func testKoreanOnlyModeHidesUntranslatedEnglish() {
        let suite = UserDefaults(suiteName: "brp.koOnly.\(UUID().uuidString)")!
        let settings = AppSettings(defaults: suite)
        settings.subtitleDisplayMode = .translatedOnly
        settings.autoTranslationMode = .realTime

        let manager = SubtitleManager(settings: settings)
        let engStream = MediaStreamInfo(
            streamIndex: 5, pid: 4608, kind: .subtitleBitmap,
            language: "eng", title: "", codecName: "hdmv_pgs_subtitle",
            width: 0, height: 0, channels: 0, sampleRate: 0, isDefault: false, isForced: false
        )
        manager.configureForMedia(
            source: .file(path: "/tmp/test_movie.mkv"),
            title: "Test Movie",
            embeddedStreams: [engStream]
        )
        XCTAssertTrue(manager.isLiveTranslationEnabled)

        // Feed an untranslated English text cue -> in Korean-only mode, originalText must NOT be shown!
        manager.handleEmbeddedSubtitleText("Like a fairy tale", startTime: 1.0, endTime: 5.0)
        manager.updatePlaybackTime(2.0)
        XCTAssertNil(manager.activePresentation.originalText, "Korean-only mode must not flash English original text")
        XCTAssertNil(manager.activePresentation.bitmapOverlay, "Korean-only mode must not show English PGS bitmap")
    }

    @MainActor
    func testProgressiveLiveTranslationCacheSaveAndReuse() async throws {
        let tmpCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("brp_live_cache_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpCacheDir) }

        let cache = SubtitleCache(directory: tmpCacheDir)
        let suite = UserDefaults(suiteName: "brp.progCache.\(UUID().uuidString)")!
        let settings = AppSettings(defaults: suite)
        settings.translationProvider = .gemini
        settings.geminiAPIKey = "mock-key"
        settings.autoTranslationMode = .realTime
        settings.subtitleDisplayMode = .translatedOnly
        settings.autoSearchOnlineSubtitles = false

        let urlCfg = URLSessionConfiguration.ephemeral
        urlCfg.protocolClasses = [MockTranslationURLProtocol.self]
        let mockSession = URLSession(configuration: urlCfg)
        var apiCallCount = 0

        MockTranslationURLProtocol.handler = { request in
            apiCallCount += 1
            let ko = (apiCallCount == 1) ? "마치 동화처럼" : "새로운 여정이 시작돼."
            let payload: [String: Any] = [
                "candidates": [["content": ["parts": [["text": "{\"translations\": [{\"id\": 0, \"ko\": \"\(ko)\"}]}"]]]]]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let source = MediaSource.bluray(path: "/Volumes/MOCK_DISC", titleIndex: 2)
        let engStream = MediaStreamInfo(
            streamIndex: 5, pid: 4608, kind: .subtitleText,
            language: "eng", title: "", codecName: "subrip",
            width: 0, height: 0, channels: 0, sampleRate: 0, isDefault: false, isForced: false
        )

        // Session 1: Live translate 1 line and flush to subtitle file
        let manager1 = SubtitleManager(
            settings: settings,
            cache: cache,
            translationService: TranslationService(session: mockSession)
        )
        manager1.configureForMedia(source: source, title: "SampleMovie", embeddedStreams: [engStream])
        manager1.updatePlaybackTime(2.0)
        manager1.handleEmbeddedSubtitleText("Like a fairy tale", startTime: 1.0, endTime: 4.5)

        try await Task.sleep(for: .milliseconds(250))
        manager1.flushLiveCacheNow()

        XCTAssertEqual(apiCallCount, 1)
        XCTAssertEqual(manager1.activePresentation.koreanText, "마치 동화처럼")
        XCTAssertEqual(manager1.savedTranslatedCueCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.translatedSRTURL(for: source).path))

        // Session 2: Reopen same media -> saved cue plays WITHOUT calling translation API!
        let manager2 = SubtitleManager(
            settings: settings,
            cache: cache,
            translationService: TranslationService(session: mockSession)
        )
        manager2.configureForMedia(source: source, title: "SampleMovie", embeddedStreams: [engStream])
        manager2.updatePlaybackTime(2.0)
        XCTAssertEqual(manager2.activePresentation.koreanText, "마치 동화처럼")

        // Same timestamp arrives again -> must NOT trigger another API call!
        manager2.handleEmbeddedSubtitleText("Like a fairy tale", startTime: 1.0, endTime: 4.5)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(apiCallCount, 1, "Cached timestamp should reuse saved subtitle file without re-translating!")

        // Unseen timestamp arrives -> translates ONLY the missing line and saves it!
        manager2.updatePlaybackTime(15.5)
        manager2.handleEmbeddedSubtitleText("A new journey begins.", startTime: 15.0, endTime: 18.0)
        try await Task.sleep(for: .milliseconds(250))
        manager2.flushLiveCacheNow()

        XCTAssertEqual(apiCallCount, 2, "Only missing line should trigger live translation")
        XCTAssertEqual(manager2.activePresentation.koreanText, "새로운 여정이 시작돼.")
        XCTAssertEqual(manager2.savedTranslatedCueCount, 2)

        // Verify saved .srt file contains both lines!
        let savedSRT = try String(contentsOf: cache.translatedSRTURL(for: source), encoding: .utf8)
        XCTAssertTrue(savedSRT.contains("마치 동화처럼"))
        XCTAssertTrue(savedSRT.contains("새로운 여정이 시작돼."))
    }

    // MARK: - Native CMediaBridge Integration Test (Synthetic MKV with Video + Audio + Embedded Subtitle)

    func testNativeMediaSessionAndSubtitleExtraction() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg binary not found for synthetic media test")
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("brp_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srtURL = tmpDir.appendingPathComponent("eng.srt")
        let mkvURL = tmpDir.appendingPathComponent("sample.mkv")

        let srt = """
        1
        00:00:00,200 --> 00:00:01,500
        Hello from native Blu-ray engine!
        """
        try srt.write(to: srtURL, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc=duration=2:size=320x240:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
            "-i", srtURL.path,
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-c:s", "srt",
            "-metadata:s:s:0", "language=eng",
            mkvURL.path
        ]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "ffmpeg failed to generate synthetic MKV")

        // 1. Open session via CMediaBridge and decode video & audio frames
        let session = try NativeMediaSession(source: .file(path: mkvURL.path), keyfilePath: nil, enableHardwareDecode: true)
        defer { session.close() }

        XCTAssertEqual(session.videoWidth, 320)
        XCTAssertEqual(session.videoHeight, 240)
        XCTAssertGreaterThan(session.duration, 1.5)

        let subStreams = session.streams.filter { $0.kind == .subtitleText }
        XCTAssertEqual(subStreams.count, 1)
        XCTAssertTrue(subStreams[0].isEnglish)

        var gotVideo = false
        var gotAudio = false
        for _ in 0..<120 {
            let frame = session.readNextFrame()
            switch frame {
            case .video(let pb, _, _, let w, let h):
                XCTAssertEqual(w, 320)
                XCTAssertEqual(h, 240)
                XCTAssertEqual(CVPixelBufferGetWidth(pb), 320)
                gotVideo = true
            case .audio(let samples, let count, let ch, let sr, _, _):
                XCTAssertGreaterThan(count, 0)
                XCTAssertEqual(ch, 2)
                XCTAssertEqual(sr, 48000)
                XCTAssertEqual(samples.count, count * ch)
                gotAudio = true
            case .eof:
                break
            default:
                break
            }
            if gotVideo && gotAudio { break }
        }
        XCTAssertTrue(gotVideo, "Should decode at least one video CVPixelBuffer")
        XCTAssertTrue(gotAudio, "Should decode at least one audio PCM frame")

        // 2. Fast offline subtitle extraction test
        var extractedTexts: [String] = []
        try MediaBridge.extractSubtitleTrack(
            source: .file(path: mkvURL.path),
            keyfilePath: nil,
            streamIndex: subStreams[0].streamIndex
        ) { _, frame in
            if case .subtitleText(let text, _, _) = frame {
                extractedTexts.append(SubtitleParser.stripFormattingTags(text))
            }
            return true
        }
        XCTAssertEqual(extractedTexts.first, "Hello from native Blu-ray engine!")
    }

    func testRealBlurayDiscPlaybackAndConcurrentExtraction() throws {
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted under /Volumes")
        }

        let keyfile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aacs/KEYDB.cfg").path
        let resolvedKeyfile = FileManager.default.fileExists(atPath: keyfile) ? keyfile : nil

        let summary = try MediaBridge.inspectBlurayDisc(path: disc.path, keyfilePath: resolvedKeyfile)
        print("[DIAG] Disc: \(summary.effectiveName), titles=\(summary.titles.count), mainTitle=\(summary.mainTitleIndex), aacs=\(summary.aacsDetected)/\(summary.aacsHandled)")
        for t in summary.titles.prefix(5) {
            print("[DIAG]   Title \(t.index): dur=\(t.formattedDuration), chapters=\(t.chapterCount), audio=\(t.audioStreamCount)(\(t.primaryAudioLanguage)), pg=\(t.pgStreamCount)(\(t.subtitleLanguages))")
        }

        let source = MediaSource.bluray(path: disc.path, titleIndex: summary.mainTitleIndex)
        let session = try NativeMediaSession(source: source, keyfilePath: resolvedKeyfile, enableHardwareDecode: true)
        defer { session.close() }

        print("[DIAG] Session opened: \(session.videoWidth)x\(session.videoHeight) @ \(session.fps)fps, dur=\(session.duration)s")
        for st in session.streams {
            print("[DIAG]   Stream #\(st.streamIndex) pid=\(st.pid) kind=\(st.kind) codec=\(st.codecName) lang=\(st.language) ch=\(st.channels) sr=\(st.sampleRate)")
        }

        let subStream = session.streams.first(where: { $0.kind == .subtitleBitmap || $0.kind == .subtitleText })

        // Launch concurrent subtitle extraction in background after 2 seconds of playback
        let extractStop = NSLock()
        var stopExtract = false
        var extractedPGSCount = 0
        let extractGroup = DispatchGroup()

        if let sub = subStream {
            extractGroup.enter()
            DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 2.0) {
                defer { extractGroup.leave() }
                print("[DIAG] Starting concurrent subtitle extraction on stream #\(sub.streamIndex)...")
                do {
                    try MediaBridge.extractSubtitleTrack(
                        source: source,
                        keyfilePath: resolvedKeyfile,
                        streamIndex: sub.streamIndex
                    ) { progress, frame in
                        extractStop.lock()
                        let shouldStop = stopExtract
                        extractStop.unlock()
                        if shouldStop { return false }
                        if case .subtitleBitmap(let overlay, let clear, _) = frame, !clear, overlay != nil {
                            extractedPGSCount += 1
                        }
                        return true
                    }
                    print("[DIAG] Extraction finished cleanly, PGS count=\(extractedPGSCount)")
                } catch {
                    print("[DIAG] Extraction error: \(error)")
                }
            }
        }

        // Read frames for 8 seconds, tracking per-second video/audio throughput & max read latency
        let startWall = CFAbsoluteTimeGetCurrent()
        var lastTick = startWall
        var secVideo = 0
        var secAudio = 0
        var totalVideo = 0
        var totalAudio = 0
        var maxReadMs = 0.0
        var lastVideoPTS = 0.0
        var lastAudioPTS = 0.0
        var hitEOF = false
        var errorCount = 0

        while CFAbsoluteTimeGetCurrent() - startWall < 8.0 {
            let t0 = CFAbsoluteTimeGetCurrent()
            let frame = session.readNextFrame()
            let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            if dtMs > maxReadMs { maxReadMs = dtMs }

            switch frame {
            case .video(_, let pts, _, _, _):
                secVideo += 1
                totalVideo += 1
                lastVideoPTS = pts
                // Simulate 24fps pacing so we don't read faster than realtime
                Thread.sleep(forTimeInterval: 0.015)
            case .audio(_, _, _, _, let pts, _):
                secAudio += 1
                totalAudio += 1
                lastAudioPTS = pts
            case .eof:
                hitEOF = true
                print("[DIAG] Unexpected EOF at t=\(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - startWall))s!")
            case .error:
                errorCount += 1
            default:
                break
            }

            if hitEOF { break }

            let now = CFAbsoluteTimeGetCurrent()
            if now - lastTick >= 1.0 {
                print(String(format: "[DIAG] t=%.1fs | vid=%d (pts=%.2f) aud=%d (pts=%.2f) maxRead=%.1fms errs=%d pgsExtracted=%d",
                             now - startWall, secVideo, lastVideoPTS, secAudio, lastAudioPTS, maxReadMs, errorCount, extractedPGSCount))
                secVideo = 0
                secAudio = 0
                maxReadMs = 0
                lastTick = now
            }
        }

        extractStop.lock()
        stopExtract = true
        extractStop.unlock()
        extractGroup.wait()

        print("[DIAG] Summary: totalVideo=\(totalVideo), totalAudio=\(totalAudio), hitEOF=\(hitEOF), errs=\(errorCount), pgsExtracted=\(extractedPGSCount)")
        XCTAssertFalse(hitEOF, "Playback hit unexpected EOF during concurrent extraction")
        XCTAssertGreaterThan(totalVideo, 60, "Expected continuous video decoding")
        XCTAssertGreaterThan(totalAudio, 40, "Expected continuous audio decoding")
    }

    @MainActor
    func testRealBlurayPlaybackEngineAndSubtitleManager() async throws {
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted under /Volumes")
        }

        let settings = AppSettings(defaults: UserDefaults(suiteName: "brp.diag.\(UUID().uuidString)")!)
        settings.autoTranslationMode = .manual
        settings.autoSearchOnlineSubtitles = false

        let engine = PlaybackEngine(settings: settings)
        let subManager = SubtitleManager(settings: settings)
        let layer = AVSampleBufferDisplayLayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        engine.displayLayer = layer

        engine.onMediaLoaded = { source, title, streams, _ in
            subManager.configureForMedia(source: source, title: title, embeddedStreams: streams)
        }
        engine.onPlaybackTimeUpdated = { time in
            subManager.updatePlaybackTime(time)
        }
        engine.onEmbeddedSubtitleText = { text, start, end in
            subManager.handleEmbeddedSubtitleText(text, startTime: start, endTime: end)
        }
        engine.onEmbeddedSubtitleBitmap = { overlay, clear, pts in
            subManager.handleEmbeddedSubtitleBitmap(overlay, clear: clear, pts: pts)
        }
        subManager.onSelectEmbeddedStream = { idx in
            engine.selectEmbeddedSubtitleStream(idx)
        }

        engine.openBluray(path: disc.path, titleIndex: nil) // Default mainTitle (exact user flow)

        // Wait until playing (up to 15s)
        let waitStart = CFAbsoluteTimeGetCurrent()
        while engine.state != .playing && CFAbsoluteTimeGetCurrent() - waitStart < 15.0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        print("[ENGINE-DIAG] State after open: \(engine.state), title=\(engine.mediaTitle), dur=\(engine.duration)s, audioStreams=\(engine.audioStreams.count), subStreams=\(engine.subtitleStreams.count)")
        XCTAssertEqual(engine.state, .playing, "PlaybackEngine should enter .playing state")

        // Let it play normally for 2s
        for sec in 1...2 {
            try await Task.sleep(for: .seconds(1))
            print(String(format: "[ENGINE-DIAG] Normal play %ds: currentTime=%.2fs state=%@", sec, engine.currentTime, "\(engine.state)"))
        }

        // Trigger streaming PGS pre-translation while playing!
        print("[ENGINE-DIAG] Triggering startPreTranslation() during active playback...")
        subManager.startPreTranslation()

        // Monitor playback for 4s during active streaming PGS scan + Vision OCR
        var lastTime = engine.currentTime
        var stalledSeconds = 0
        for sec in 1...4 {
            try await Task.sleep(for: .seconds(1))
            let cur = engine.currentTime
            let advanced = cur - lastTime
            if advanced < 0.2 { stalledSeconds += 1 }
            lastTime = cur
            print(String(format: "[ENGINE-DIAG] During pre-translate %ds: currentTime=%.2fs (+%.2fs) state=%@ preProg=%.1f%% (%@)",
                         sec, cur, advanced, "\(engine.state)",
                         subManager.preTranslationProgress.fraction * 100,
                         subManager.preTranslationProgress.statusMessage))
        }

        // Now test SEEKING while pre-translation is actively running (previously caused audioEngine.flush deadlock!)
        print("[ENGINE-DIAG] Seeking to 60.0s during active pre-translation...")
        engine.seek(to: 60.0)
        try await Task.sleep(for: .seconds(1))
        lastTime = engine.currentTime
        for sec in 1...4 {
            try await Task.sleep(for: .seconds(1))
            let cur = engine.currentTime
            let advanced = cur - lastTime
            if advanced < 0.2 { stalledSeconds += 1 }
            lastTime = cur
            print(String(format: "[ENGINE-DIAG] Post-seek %ds: currentTime=%.2fs (+%.2fs) state=%@ preProg=%.1f%% (%@)",
                         sec, cur, advanced, "\(engine.state)",
                         subManager.preTranslationProgress.fraction * 100,
                         subManager.preTranslationProgress.statusMessage))
        }

        // Test clean pause -> resume -> cancel -> stop (verifies zero deadlocks)
        engine.pause()
        try await Task.sleep(for: .milliseconds(300))
        engine.play()
        try await Task.sleep(for: .milliseconds(400))

        subManager.cancelPreTranslation()
        engine.stopPlayback(keepIdle: true)

        XCTAssertLessThanOrEqual(stalledSeconds, 1, "Video playback stalled for \(stalledSeconds)s during pre-translation/seek!")
    }

    func testRealBlurayPGSOCRAndAppleTranslationStatus() async throws {
        // 1. Check macOS Apple Translation en -> ko availability
        let availability = LanguageAvailability()
        let status = await availability.status(
            from: Locale.Language(identifier: "en"),
            to: Locale.Language(identifier: "ko")
        )
        print("[TRANSLATE-DIAG] Apple Translation en->ko status: \(status)")

        // 2. Test fastMode Vision OCR on real Blu-ray PGS subtitle bitmaps + measure frame read max latency
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted")
        }
        let keyfile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aacs/KEYDB.cfg").path
        let resolvedKeyfile = FileManager.default.fileExists(atPath: keyfile) ? keyfile : nil

        let summary = try MediaBridge.inspectBlurayDisc(path: disc.path, keyfilePath: resolvedKeyfile)
        let source = MediaSource.bluray(path: disc.path, titleIndex: summary.mainTitleIndex)
        let session = try NativeMediaSession(source: source, keyfilePath: resolvedKeyfile, enableHardwareDecode: true)
        defer { session.close() }

        let ocr = PGSOCREngine()
        var videoReadTimesMs: [Double] = []
        var recognizedLines: [String] = []

        // Read ~150 video frames (~6 seconds of Blu-ray) and measure double-buffer read latency + PGS OCR
        let start = CFAbsoluteTimeGetCurrent()
        while videoReadTimesMs.count < 150 && CFAbsoluteTimeGetCurrent() - start < 12.0 {
            let t0 = CFAbsoluteTimeGetCurrent()
            let frame = session.readNextFrame()
            let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            switch frame {
            case .video:
                videoReadTimesMs.append(dtMs)
                // Simulate 24fps pacing (41.7ms) so async prefetch has realistic time to fill slot 2
                if dtMs < 40.0 {
                    try await Task.sleep(for: .milliseconds(Int(40.0 - dtMs)))
                }
            case .subtitleBitmap(let overlay, let clear, let pts) where !clear:
                if let overlay {
                    let ocrT0 = CFAbsoluteTimeGetCurrent()
                    let text = await ocr.recognizeText(from: overlay.image, languages: ["en-US"], fastMode: true)
                    let ocrMs = (CFAbsoluteTimeGetCurrent() - ocrT0) * 1000.0
                    if let text {
                        recognizedLines.append(text)
                        print(String(format: "[PGS-OCR-DIAG] pts=%.2fs (%.1fms): \"%@\"", pts, ocrMs, text.replacingOccurrences(of: "\n", with: " / ")))
                    }
                }
            default:
                break
            }
        }

        let sorted = videoReadTimesMs.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)]
        let maxMs = sorted.last ?? 0
        print(String(format: "[PERF-DIAG] %d video frames decoded: p95=%.2fms, max=%.2fms, pgsLines=%d",
                     videoReadTimesMs.count, p95, maxMs, recognizedLines.count))
        XCTAssertLessThan(p95, 35.0, "95th percentile video frame decode/read should stay under 35ms (24fps budget = 41.7ms)")
    }

    func testRealBlurayInteractiveHDMVMenu() throws {
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted")
        }
        let keyfile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aacs/KEYDB.cfg").path
        let resolvedKeyfile = FileManager.default.fileExists(atPath: keyfile) ? keyfile : nil

        let summary = try MediaBridge.inspectBlurayDisc(path: disc.path, keyfilePath: resolvedKeyfile)
        print("[MENU-DIAG] Disc=\(summary.effectiveName) topMenuSupported=\(summary.topMenuSupported) bdj=\(summary.bdjDetected)")
        guard summary.topMenuSupported && !summary.bdjDetected else {
            throw XCTSkip("Disc does not have an HDMV top menu")
        }

        let source = MediaSource.bluray(path: disc.path, titleIndex: 0)
        let session = try NativeMediaSession(source: source, keyfilePath: resolvedKeyfile, enableHardwareDecode: true, menuMode: true)
        defer {
            session.requestStop()
            session.close()
        }

        XCTAssertTrue(session.isMenuMode)

        var videoFrames = 0
        var overlayUpdates = 0
        var igSize = CGSize.zero
        var sentDownKey = false
        let start = CFAbsoluteTimeGetCurrent()

        while CFAbsoluteTimeGetCurrent() - start < 6.0 {
            let frame = session.readNextFrame()
            if case .video = frame {
                videoFrames += 1
            }
            if let (img, visible) = session.pollMenuOverlay(), visible, let img {
                overlayUpdates += 1
                igSize = CGSize(width: img.width, height: img.height)
                print("[MENU-DIAG] IG Menu Overlay #\(overlayUpdates): \(img.width)x\(img.height), menuVisible=\(session.isMenuVisible), videoFrames=\(videoFrames)")
                if overlayUpdates == 1 {
                    let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("bluray_ig_menu.png")
                    if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) {
                        CGImageDestinationAddImage(dest, img, nil)
                        CGImageDestinationFinalize(dest)
                    }
                    try? FileManager.default.removeItem(at: outURL)
                }
                if !sentDownKey && videoFrames >= 10 {
                    sentDownKey = true
                    _ = session.sendMenuKey(.down)
                }
            }
            if !sentDownKey && videoFrames >= 15 && overlayUpdates >= 1 {
                sentDownKey = true
                _ = session.sendMenuKey(.down)
            }
            if videoFrames >= 30 && overlayUpdates >= 2 { break }
        }

        print("[MENU-DIAG] Summary: videoFrames=\(videoFrames), overlayUpdates=\(overlayUpdates) (\(Int(igSize.width))x\(Int(igSize.height))), menuVisible=\(session.isMenuVisible)")
        XCTAssertGreaterThan(videoFrames, 10, "Should decode menu background video frames")
        XCTAssertGreaterThanOrEqual(overlayUpdates, 1, "Should render real Blu-ray HDMV IG interactive menu overlay")
    }

    func testRealBlurayAudioDiagnostics() throws {
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted")
        }
        let keyfile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aacs/KEYDB.cfg").path
        let resolvedKeyfile = FileManager.default.fileExists(atPath: keyfile) ? keyfile : nil

        // 1. Check menu mode audio
        let menuSource = MediaSource.bluray(path: disc.path, titleIndex: 0)
        let menuSession = try NativeMediaSession(source: menuSource, keyfilePath: resolvedKeyfile, enableHardwareDecode: true, menuMode: true)
        print("[AUDIO-DIAG] Menu activeAudio=\(menuSession.activeAudioStreamIndex), streams=\(menuSession.streams.filter { $0.kind == .audio }.map { "#\($0.streamIndex):\($0.codecName)(\($0.language),sr=\($0.sampleRate),ch=\($0.channels))" })")
        var menuAudCount = 0
        var menuAudSamples = 0
        var menuVidCount = 0
        let t0 = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() - t0 < 2.0 && menuVidCount < 60 {
            switch menuSession.readNextFrame() {
            case .video: menuVidCount += 1
            case .audio(_, let fc, let ch, let sr, let pts, _):
                menuAudCount += 1
                menuAudSamples += fc
                if menuAudCount <= 5 {
                    print("[AUDIO-DIAG] Menu aud #\(menuAudCount): frameCount=\(fc) ch=\(ch) sr=\(sr) pts=\(String(format: "%.3f", pts))")
                }
            default: break
            }
        }
        print("[AUDIO-DIAG] Menu 2s: vid=\(menuVidCount), audFrames=\(menuAudCount), totalSamples=\(menuAudSamples) (\(String(format: "%.2f", Double(menuAudSamples)/48000.0))s)")
        menuSession.requestStop()
        menuSession.close()

        // 2. Check Episode 1 TrueHD Japanese (Stream #3) vs AC-3 Japanese (Stream #4)
        let epSource = MediaSource.bluray(path: disc.path, titleIndex: 2)
        let epSession = try NativeMediaSession(source: epSource, keyfilePath: resolvedKeyfile, enableHardwareDecode: true, menuMode: false)
        defer { epSession.close() }
        print("[AUDIO-DIAG] Ep1 default activeAudio=\(epSession.activeAudioStreamIndex), audioStreams=\(epSession.streams.filter { $0.kind == .audio }.map { "#\($0.streamIndex):\($0.codecName)(\($0.language),sr=\($0.sampleRate),ch=\($0.channels))" })")

        for audioStream in epSession.streams.filter({ $0.kind == .audio && $0.language == "jpn" }) {
            _ = epSession.seek(to: 10.0)
            _ = epSession.selectAudioStream(audioStream.streamIndex)
            var aCount = 0
            var aSamples = 0
            var vCount = 0
            var minFc = Int.max
            var maxFc = 0
            var firstAPTS = -1.0
            var lastAPTS = -1.0
            let s0 = CFAbsoluteTimeGetCurrent()
            while CFAbsoluteTimeGetCurrent() - s0 < 2.0 && vCount < 48 {
                switch epSession.readNextFrame() {
                case .video: vCount += 1
                case .audio(_, let fc, _, _, let pts, _):
                    aCount += 1
                    aSamples += fc
                    minFc = min(minFc, fc)
                    maxFc = max(maxFc, fc)
                    if firstAPTS < 0 { firstAPTS = pts }
                    lastAPTS = pts
                default: break
                }
            }
            print("[AUDIO-DIAG] Ep1 stream #\(audioStream.streamIndex) (\(audioStream.codecName)): vid=\(vCount), audFrames=\(aCount), fc=\(minFc)..\(maxFc), totalAudioDur=\(String(format: "%.2f", Double(aSamples)/48000.0))s, ptsSpan=\(String(format: "%.2f", lastAPTS - firstAPTS))s")
        }

        // 3. Verify AudioOutputEngine coalescing with real Japanese TrueHD 40-sample frames (no slow-motion drift!)
        let audioOut = AudioOutputEngine()
        audioOut.volume = 0.0 // silent during automated test
        audioOut.startIfNeeded()
        defer { audioOut.stop() }

        _ = epSession.seek(to: 20.0)
        if let truehdJpn = epSession.streams.first(where: { $0.kind == .audio && $0.language == "jpn" && $0.codecName == "truehd" }) {
            _ = epSession.selectAudioStream(truehdJpn.streamIndex)
            var fedFrames = 0
            let feedStart = CFAbsoluteTimeGetCurrent()
            while fedFrames < 2400 && CFAbsoluteTimeGetCurrent() - feedStart < 3.0 {
                if case .audio(let samples, let fc, let ch, _, let pts, _) = epSession.readNextFrame() {
                    audioOut.enqueueInterleavedFloat(samples: samples, frameCount: fc, channels: ch, pts: pts)
                    fedFrames += 1
                }
            }
            let queuedBefore = audioOut.queuedDurationSeconds
            Thread.sleep(forTimeInterval: 1.0)
            let queuedAfter = audioOut.queuedDurationSeconds
            let consumed = queuedBefore - queuedAfter
            print(String(format: "[AUDIO-DIAG] TrueHD coalesced playback: fed=%d tiny frames, queuedBefore=%.2fs, queuedAfter=%.2fs, consumedIn1s=%.2fs",
                         fedFrames, queuedBefore, queuedAfter, consumed))
            XCTAssertGreaterThan(consumed, 0.80, "TrueHD audio must play at real-time 1.0x speed, not slow-motion! (consumed=\(consumed)s in 1s)")
            XCTAssertLessThan(consumed, 1.25, "TrueHD audio must not play too fast")
        }
    }

    func testRealBlurayJapaneseAudioExtractionToWAV() throws {
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted")
        }
        let keyfile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aacs/KEYDB.cfg").path
        let resolvedKeyfile = FileManager.default.fileExists(atPath: keyfile) ? keyfile : nil

        let source = MediaSource.bluray(path: disc.path, titleIndex: 2)
        let session = try NativeMediaSession(source: source, keyfilePath: resolvedKeyfile, enableHardwareDecode: true, menuMode: false)
        let jpnAudio = session.streams.first(where: { $0.kind == .audio && $0.language == "jpn" })
        session.close()

        let stream = try XCTUnwrap(jpnAudio, "Expected Japanese audio stream on disc")
        let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("bluray_jpn_10s.wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }

        let t0 = CFAbsoluteTimeGetCurrent()
        try MediaBridge.extractAudioToWAV(
            source: source,
            keyfilePath: resolvedKeyfile,
            streamIndex: stream.streamIndex,
            outputURL: tmpWav,
            maxSeconds: 10.0
        ) { _ in true }
        let elapsed = CFAbsoluteTimeGetCurrent() - t0

        let attrs = try FileManager.default.attributesOfItem(atPath: tmpWav.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        print(String(format: "[WAV-DIAG] Extracted 10s Japanese audio (stream #%d %@) -> %d bytes in %.2fs (whisper-cli: %@)",
                     stream.streamIndex, stream.codecName, size, elapsed, AudioSubtitleGenerator.locateWhisperCLI() ?? "missing"))

        // 10s @ 16kHz mono 16-bit PCM = 320,000 bytes + 44 header bytes
        XCTAssertGreaterThan(size, 300_000, "Expected ~320KB WAV for 10s @ 16kHz mono PCM")
        XCTAssertNotNil(AudioSubtitleGenerator.locateWhisperCLI(), "whisper-cli should be installed")
    }

    func testRealBlurayJapaneseWhisperTranscription() async throws {
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted")
        }
        let generator = AudioSubtitleGenerator()
        guard generator.isModelDownloaded, AudioSubtitleGenerator.locateWhisperCLI() != nil else {
            throw XCTSkip("Whisper CLI or model not installed")
        }

        let keyfile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aacs/KEYDB.cfg").path
        let resolvedKeyfile = FileManager.default.fileExists(atPath: keyfile) ? keyfile : nil

        let source = MediaSource.bluray(path: disc.path, titleIndex: 2)
        let session = try NativeMediaSession(source: source, keyfilePath: resolvedKeyfile, enableHardwareDecode: true, menuMode: false)
        let jpnAudio = session.streams.first(where: { $0.kind == .audio && $0.language == "jpn" })
        session.close()
        let stream = try XCTUnwrap(jpnAudio)

        let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("bluray_jpn_45s_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }

        try MediaBridge.extractAudioToWAV(
            source: source,
            keyfilePath: resolvedKeyfile,
            streamIndex: stream.streamIndex,
            outputURL: tmpWav,
            maxSeconds: 45.0
        ) { _ in true }

        final class ProgressTracker: @unchecked Sendable {
            let lock = NSLock()
            var maxProgress = 0.0
            var callbacks = 0
            func record(_ p: Double) {
                lock.lock()
                if p > maxProgress { maxProgress = p }
                callbacks += 1
                lock.unlock()
            }
        }
        let tracker = ProgressTracker()
        let t0 = CFAbsoluteTimeGetCurrent()
        let cues = try await generator.transcribeWAV(
            wavURL: tmpWav,
            languageCode: "ja",
            modelURL: generator.defaultModelPath
        ) { prog in
            tracker.record(prog)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        let maxProgress = tracker.maxProgress
        let progressCallbacks = tracker.callbacks

        print(String(format: "[WHISPER-DIAG] Transcribed 45s Blu-ray Japanese audio in %.2fs -> %d cues, maxProgress=%.0f%%, callbacks=%d",
                     elapsed, cues.count, maxProgress * 100, progressCallbacks))
        for cue in cues.prefix(5) {
            print(String(format: "[WHISPER-DIAG]   [%.1f -> %.1f] %@", cue.startTime, cue.endTime, cue.originalText))
        }

        XCTAssertGreaterThan(cues.count, 0, "Whisper should transcribe Japanese cues from mounted Blu-ray audio")
        XCTAssertEqual(maxProgress, 1.0, accuracy: 0.01, "Progress should reach 100% without deadlocking")
    }

    @MainActor
    func testFullUserFlowBlurayMenuToEpisodeJapaneseAudioAndSubtitles() async throws {
        let discs = DiscDetector.detectMountedBlurayDiscs()
        guard let disc = discs.first else {
            throw XCTSkip("No physical Blu-ray disc mounted")
        }

        let suite = UserDefaults(suiteName: "brp.e2e.\(UUID().uuidString)")!
        let settings = AppSettings(defaults: suite)
        settings.autoTranslationMode = .manual
        settings.autoSearchOnlineSubtitles = false

        let engine = PlaybackEngine(settings: settings)
        let subManager = SubtitleManager(settings: settings)
        let layer = AVSampleBufferDisplayLayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        engine.displayLayer = layer

        var receivedPGSCount = 0
        engine.onMediaLoaded = { source, title, streams, _ in
            subManager.configureForMedia(source: source, title: title, embeddedStreams: streams)
        }
        engine.onPlaybackTimeUpdated = { time in
            subManager.updatePlaybackTime(time)
        }
        engine.onEmbeddedSubtitleText = { text, start, end in
            subManager.handleEmbeddedSubtitleText(text, startTime: start, endTime: end)
        }
        engine.onEmbeddedSubtitleBitmap = { overlay, clear, pts in
            if !clear && overlay != nil { receivedPGSCount += 1 }
            subManager.handleEmbeddedSubtitleBitmap(overlay, clear: clear, pts: pts)
        }
        subManager.onSelectEmbeddedStream = { idx in
            engine.selectEmbeddedSubtitleStream(idx)
        }

        // 1. Launch real Blu-ray Original Menu
        engine.openBlurayMenu(path: disc.path)
        engine.volume = 0.0

        let openDeadline = CFAbsoluteTimeGetCurrent() + 12.0
        while (!engine.isInteractiveMenuVisible || engine.menuOverlayImage == nil) && CFAbsoluteTimeGetCurrent() < openDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        print("[E2E] Top Menu ready: visible=\(engine.isInteractiveMenuVisible), overlay=\(engine.menuOverlayImage != nil), menuAudioStreams=\(engine.audioStreams.map { "\($0.language):\($0.codecName)" })")
        XCTAssertTrue(engine.isInteractiveMenuVisible, "Blu-ray Top Menu should become visible")
        XCTAssertNotNil(engine.menuOverlayImage, "Blu-ray Top Menu IG overlay should be rendered")

        // 2. Press Enter on 'Play All' (wait briefly for menu intro animation to enable buttons)
        try await Task.sleep(for: .milliseconds(1200))
        print("[E2E] Pressing Enter on 'Play All' in real Blu-ray Top Menu...")
        engine.sendMenuKey(.enter)

        // Wait for playlist transition into real episode with Japanese + English audio & PGS subtitles!
        let transitionDeadline = CFAbsoluteTimeGetCurrent() + 12.0
        while CFAbsoluteTimeGetCurrent() < transitionDeadline {
            let hasJpn = engine.audioStreams.contains { $0.language.lowercased().hasPrefix("jpn") }
            if hasJpn && !engine.subtitleStreams.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(150))
        }

        print("[E2E] After Play All: dur=\(String(format: "%.1f", engine.duration))s, menuVisible=\(engine.isInteractiveMenuVisible), audioStreams=\(engine.audioStreams.map { "#\($0.streamIndex):\($0.languageDisplayName)(\($0.codecName))" }), subStreams=\(engine.subtitleStreams.map { "#\($0.streamIndex):\($0.language)(\($0.codecName))" }), subManagerTracks=\(subManager.availableTracks.count)")

        let jpnStream = engine.audioStreams.first(where: { $0.language.lowercased().hasPrefix("jpn") })
        let engStream = engine.audioStreams.first(where: { $0.language.lowercased().hasPrefix("eng") })
        XCTAssertNotNil(jpnStream, "Episode launched from Blu-ray menu MUST expose Japanese audio stream!")
        XCTAssertNotNil(engStream, "Episode launched from Blu-ray menu MUST expose English audio stream!")
        XCTAssertFalse(engine.subtitleStreams.isEmpty, "Episode launched from Blu-ray menu MUST expose PGS subtitle streams!")
        XCTAssertGreaterThan(subManager.availableTracks.count, 0, "SubtitleManager MUST auto-configure tracks after menu Play!")

        // 3. Switch audio to Japanese and verify smooth 1.0x playback for 4s
        if let jpn = jpnStream {
            engine.selectAudioStream(jpn.streamIndex)
            print("[E2E] Selected Japanese audio stream #\(jpn.streamIndex) (\(jpn.codecName))")
        }

        var prevTime = engine.currentTime
        var firstSecTime: TimeInterval = 0
        var stalledSecs = 0
        for s in 1...4 {
            try await Task.sleep(for: .seconds(1))
            let cur = engine.currentTime
            if s == 1 { firstSecTime = cur }
            let delta = cur - prevTime
            if delta < 0.25 { stalledSecs += 1 }
            prevTime = cur
            print(String(format: "[E2E] Japanese play %ds: t=%.2fs (+%.2fs) activeAudio=#%d pgsReceived=%d",
                         s, cur, delta, engine.activeAudioStreamIndex, receivedPGSCount))
        }
        XCTAssertLessThan(firstSecTime, 1.9, "Menu-mode PTS must start at ~0s without +2.5s demuxer read-ahead offset! (got \(firstSecTime)s at 1s)")
        XCTAssertLessThanOrEqual(stalledSecs, 1, "Japanese audio playback should advance smoothly at ~1.0x")

        // 3b. Verify seeking in Menu Mode lands accurately without PTS drift
        engine.seek(to: 150.0)
        try await Task.sleep(for: .milliseconds(900))
        let postSeekTime = engine.currentTime
        print(String(format: "[E2E] Menu-mode seek(150.0s) landed at t=%.2fs", postSeekTime))
        XCTAssertGreaterThan(postSeekTime, 148.0, "Menu-mode seek should land near 150s")
        XCTAssertLessThan(postSeekTime, 153.5, "Menu-mode seek should not jump ahead")

        // 4. Return to Top Menu via openTopMenu() and verify menu reappears cleanly
        print("[E2E] Calling openTopMenu() to return to Blu-ray Top Menu...")
        engine.openTopMenu()
        let menuBackDeadline = CFAbsoluteTimeGetCurrent() + 8.0
        while !engine.isInteractiveMenuVisible && CFAbsoluteTimeGetCurrent() < menuBackDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        print("[E2E] Returned to Top Menu: visible=\(engine.isInteractiveMenuVisible), overlay=\(engine.menuOverlayImage != nil)")
        XCTAssertTrue(engine.isInteractiveMenuVisible, "openTopMenu() should return to interactive Top Menu")

        engine.stopPlayback(keepIdle: true)
    }

    func testWhisperHallucinationCollapseAndWAVAlignment() throws {
        // 1. Unit test: repetition hallucination loop collapse (3+ consecutive identical lines)
        var loopCues: [SubtitleCue] = [
            SubtitleCue(startTime: 10.0, endTime: 12.0, originalText: "おはよう"),
            SubtitleCue(startTime: 12.5, endTime: 13.5, originalText: "おはよう"), // 2x legitimate echo -> keep
        ]
        for i in 0..<10 {
            let t = 100.0 + Double(i)
            loopCues.append(SubtitleCue(startTime: t, endTime: t + 1.0, originalText: "繰り返しの幻覚テスト"))
        }
        loopCues.append(SubtitleCue(startTime: 115.0, endTime: 117.0, originalText: "次のセリフ"))

        let collapsed = AudioSubtitleGenerator.collapseRepetitionLoops(loopCues)
        XCTAssertEqual(collapsed.count, 4, "2x legitimate lines kept, 10x hallucination loop collapsed to 1")
        XCTAssertEqual(collapsed[0].originalText, "おはよう")
        XCTAssertEqual(collapsed[1].originalText, "おはよう")
        XCTAssertEqual(collapsed[2].originalText, "繰り返しの幻覚テスト")
        XCTAssertEqual(collapsed[3].originalText, "次のセリフ")

        // 2. Self-contained 16kHz Mono PCM WAV speech-onset alignment test (no external files required)
        let sampleRate = 16000
        let totalSecs = 14
        var pcm = [Int16](repeating: 0, count: sampleRate * totalSecs)
        func writeTone(from startSec: Double, to endSec: Double, amplitude: Double = 6000.0) {
            let s0 = max(0, Int(startSec * Double(sampleRate)))
            let s1 = min(pcm.count, Int(endSec * Double(sampleRate)))
            for i in s0..<s1 {
                pcm[i] = Int16(sin(Double(i) * 2.0 * .pi * 440.0 / Double(sampleRate)) * amplitude)
            }
        }
        // Speech bursts at [4.0s..6.2s] and [9.5s..9.85s] and [11.2s..13.0s]
        writeTone(from: 4.0, to: 6.2)
        writeTone(from: 9.5, to: 9.85)
        writeTone(from: 11.2, to: 13.0)

        let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("test_wav_align_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }
        var wavData = Data()
        let dataBytes = UInt32(pcm.count * 2)
        func appendU32(_ v: UInt32) { var le = v.littleEndian; wavData.append(Data(bytes: &le, count: 4)) }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; wavData.append(Data(bytes: &le, count: 2)) }
        wavData.append(contentsOf: "RIFF".utf8)
        appendU32(36 + dataBytes)
        wavData.append(contentsOf: "WAVEfmt ".utf8)
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // Mono
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2)
        appendU16(16)
        wavData.append(contentsOf: "data".utf8)
        appendU32(dataBytes)
        pcm.withUnsafeBufferPointer { ptr in
            wavData.append(UnsafeBufferPointer(start: UnsafeRawPointer(ptr.baseAddress!).assumingMemoryBound(to: UInt8.self), count: Int(dataBytes)))
        }
        try wavData.write(to: tmpWav)

        let silenceStretchedCues = [
            SubtitleCue(startTime: 0.5, endTime: 6.3, originalText: "前の無音を含んだセリフ"), // true onset: 4.0s
            SubtitleCue(startTime: 6.3, endTime: 9.9, originalText: "はい"),                  // true onset: 9.5s (short)
            SubtitleCue(startTime: 9.9, endTime: 13.1, originalText: "次のセリフです")         // true onset: 11.2s
        ]

        let refined = AudioSubtitleGenerator.refineCuesWithWAV(silenceStretchedCues, wavURL: tmpWav)
        XCTAssertEqual(refined.count, 3)
        XCTAssertEqual(refined[0].startTime, 3.9, accuracy: 0.20, "Leading silence should snap near 4.0s onset")
        XCTAssertEqual(refined[1].startTime, 9.4, accuracy: 0.20, "Short cue should snap near 9.5s onset")
        XCTAssertGreaterThanOrEqual(refined[1].endTime - refined[1].startTime, 0.95, "Short cue gets readable minimum hold")
        XCTAssertLessThan(refined[1].endTime, refined[2].startTime, "Minimum hold must not overlap next cue")
        XCTAssertEqual(refined[2].startTime, 11.1, accuracy: 0.20, "Third cue should snap near 11.2s onset")
    }

    func testAudioOutputEngineNoStartupOrFlushDrift() {
        let audioOut = AudioOutputEngine()
        audioOut.volume = 0.0
        audioOut.startIfNeeded()
        audioOut.flush(newBasePTS: 10.0)
        defer { audioOut.stop() }

        // Simulate 1.2s optical drive spin-up / seek latency BEFORE first audio buffer arrives!
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertNil(audioOut.currentMediaTime(), "Clock should not run before first buffer is scheduled")

        // Enqueue 2.5s of silence starting at pts=10.0s (in 2048-frame chunks @ 48kHz stereo)
        let chunkFrames = 2048
        let zeros = [Float](repeating: 0.0, count: chunkFrames * 2)
        for i in 0..<60 {
            let pts = 10.0 + Double(i * chunkFrames) / 48000.0
            audioOut.enqueueInterleavedFloat(samples: zeros, frameCount: chunkFrames, channels: 2, pts: pts)
        }

        let tImmediate = audioOut.currentMediaTime() ?? -1
        print(String(format: "[CLOCK-DIAG] After 1.2s pre-buffer wait, immediate currentMediaTime=%.3fs (expected ~10.0s)", tImmediate))
        XCTAssertEqual(tImmediate, 10.0, accuracy: 0.15, "Audio clock MUST NOT include pre-buffer startup/seek delay!")

        // Allow CoreAudio output device warmup, then measure steady-state 0.6s delta
        Thread.sleep(forTimeInterval: 0.4)
        let tWarm = audioOut.currentMediaTime() ?? -1
        Thread.sleep(forTimeInterval: 0.6)
        let tAfter = audioOut.currentMediaTime() ?? -1
        let delta = tAfter - tWarm
        print(String(format: "[CLOCK-DIAG] Steady-state 0.6s playback: %.3fs -> %.3fs (delta=%.3fs)", tWarm, tAfter, delta))
        XCTAssertEqual(delta, 0.6, accuracy: 0.15, "Audio clock should advance smoothly at 1.0x from exact buffer PTS")
    }

    @MainActor
    func testSubtitleOffsetImmediateRefreshAndDirection() throws {
        let suite = UserDefaults(suiteName: "brp.offset.\(UUID().uuidString)")!
        let settings = AppSettings(defaults: suite)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("brp_offset_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srtURL = tmpDir.appendingPathComponent("sample.ko.srt")
        let srt = """
        1
        00:00:10,000 --> 00:00:12,000
        대사 A

        2
        00:00:15,000 --> 00:00:17,000
        대사 B
        """
        try srt.write(to: srtURL, atomically: true, encoding: .utf8)

        let manager = SubtitleManager(settings: settings, cache: SubtitleCache(directory: tmpDir))
        manager.loadExternalSubtitleFile(url: srtURL)

        // At 0.0s offset: t=10.5s shows "대사 A"
        manager.updatePlaybackTime(10.5)
        XCTAssertEqual(manager.activePresentation.koreanText, "대사 A")

        // +5.0s offset (delay subtitles by 5s): t=10.5s is now empty, t=15.5s shows "대사 A"!
        settings.subtitleOffsetSeconds = 5.0
        manager.refreshActiveSubtitle()
        XCTAssertNil(manager.activePresentation.koreanText, "With +5s delay, 10s cue should not show at 10.5s")
        manager.updatePlaybackTime(15.5)
        XCTAssertEqual(manager.activePresentation.koreanText, "대사 A", "With +5s delay, 10s cue should show at 15.5s")

        // -5.0s offset (earlier by 5s): t=10.5s shows "대사 B" (originally at 15s)!
        settings.subtitleOffsetSeconds = -5.0
        manager.updatePlaybackTime(10.5)
        XCTAssertEqual(manager.activePresentation.koreanText, "대사 B", "With -5s offset, 15s cue should show at 10.5s")
    }

    @MainActor
    func testPlaybackResumePointPersistenceAndCleanup() {
        let suiteName = "brp.resume.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = AppSettings(defaults: defaults)

        let playAll = MediaSource.bluray(path: "/Volumes/SAMPLE_BLURAY_DISC", titleIndex: 11)
        let ep1 = MediaSource.bluray(path: "/Volumes/SAMPLE_BLURAY_DISC", titleIndex: 2)
        settings.recordRecent(path: playAll.path, title: "Sample Blu-ray Disc", isBluray: true, titleIndex: 11)

        // 1. Too early (< 15s) -> should not create resume point
        settings.saveResumePosition(8.0, duration: 11752.7, for: playAll)
        XCTAssertNil(settings.resumePoint(for: playAll))

        // 2. Meaningful position -> saved and persisted across app relaunch
        settings.saveResumePosition(3725.0, duration: 11752.7, for: playAll, mediaTitle: "Sample Blu-ray Disc")
        settings.saveResumePosition(420.0, duration: 1472.0, for: ep1, mediaTitle: "Sample Blu-ray Disc")

        let reloaded = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        let savedPlayAll = reloaded.resumePoint(for: playAll)
        let savedEp1 = reloaded.resumePoint(for: ep1)
        XCTAssertEqual(savedPlayAll?.position ?? 0, 3725.0, accuracy: 0.1)
        XCTAssertEqual(savedPlayAll?.formattedPosition, "1:02:05")
        XCTAssertEqual(savedEp1?.position ?? 0, 420.0, accuracy: 0.1)
        XCTAssertEqual(reloaded.recentItems.first?.lastPosition ?? 0, 420.0, accuracy: 0.1)

        // 3. Reaching end (>= 98% or < 15s left) -> automatically clears resume point
        reloaded.saveResumePosition(11745.0, duration: 11752.7, for: playAll)
        XCTAssertNil(reloaded.resumePoint(for: playAll), "Finished playback should clear saved resume point")
        XCTAssertNotNil(reloaded.resumePoint(for: ep1), "Other titles on the same disc stay intact")
    }

    func testGeminiConnectionTestRejectsEmptyKeyWithoutFallback() async {
        let svc = TranslationService()
        let config = TranslationConfig(provider: .gemini, geminiAPIKey: "", geminiModel: "gemini-2.5-flash")
        do {
            _ = try await svc.testConnection(config: config)
            XCTFail("Empty Gemini API key must fail connection test rather than falling back to Apple Translate")
        } catch let err as BlueRayCore.TranslationError {
            if case .missingAPIKey(.gemini) = err {
                // expected!
            } else {
                XCTFail("Expected missingAPIKey(.gemini), got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testLiveLLMModelCatalogDiscoveryAndSorting() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockTranslationURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)

        MockTranslationURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "AQ.mock-key")
            XCTAssertTrue(request.url?.absoluteString.contains("/v1beta/models") == true)
            let payload: [String: Any] = [
                "models": [
                    ["name": "models/gemini-2.5-flash-preview-tts", "displayName": "TTS", "supportedGenerationMethods": ["generateContent"]],
                    ["name": "models/gemini-2.5-flash", "displayName": "Gemini 2.5 Flash", "supportedGenerationMethods": ["generateContent"]],
                    ["name": "models/gemini-3.5-flash", "displayName": "Gemini 3.5 Flash", "supportedGenerationMethods": ["generateContent"]],
                    ["name": "models/gemini-4-neon", "displayName": "Gemini 4 Neon", "supportedGenerationMethods": ["generateContent"]],
                    ["name": "models/gemini-flash-latest", "displayName": "Gemini Flash Latest", "supportedGenerationMethods": ["generateContent"]],
                    ["name": "models/gemini-embedding-001", "displayName": "Embedding", "supportedGenerationMethods": ["embedContent"]],
                    ["name": "models/gemini-3-flash-preview", "displayName": "Gemini 3 Flash Preview", "supportedGenerationMethods": ["generateContent"]]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }

        let suiteName = "brp.models.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        settings.geminiAPIKey = "AQ.mock-key"
        settings.geminiModel = "gemini-old-removed-model"

        let svc = TranslationService(session: mockSession)
        await settings.refreshAvailableModels(using: svc)

        let ids = settings.cachedGeminiModels.map(\.id)
        XCTAssertEqual(ids, ["gemini-flash-latest", "gemini-4-neon", "gemini-3.5-flash", "gemini-3-flash-preview", "gemini-2.5-flash"])
        XCTAssertEqual(settings.geminiModel, "gemini-flash-latest", "Removed/unknown model should auto-upgrade to gemini-flash-latest")
        XCTAssertNotNil(settings.lastModelCatalogSyncDate)

        // Verify persistence across app relaunch
        let reloaded = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reloaded.cachedGeminiModels.map(\.id), ids)
    }

    // MARK: - Helper to render a PGS-like transparent subtitle bitmap

    private func renderSyntheticPGSBitmap(text: String) -> CGImage? {
        let width = 760
        let height = 100
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 42, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        ctx.textPosition = CGPoint(x: 40, y: 32)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }
}

private final class MockTranslationURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

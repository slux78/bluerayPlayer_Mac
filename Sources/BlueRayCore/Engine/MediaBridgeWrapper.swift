import Foundation
import CoreVideo
import CoreGraphics
import CMediaBridge

public enum MediaBridgeError: LocalizedError {
    case openFailed(String)
    case invalidSource(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg), .invalidSource(let msg):
            return msg
        }
    }
}

public enum DecodedMediaFrame: @unchecked Sendable {
    case video(pixelBuffer: CVPixelBuffer, pts: TimeInterval, duration: TimeInterval, width: Int, height: Int)
    case audio(samples: [Float], frameCount: Int, channels: Int, sampleRate: Int, pts: TimeInterval, duration: TimeInterval)
    case subtitleText(text: String, startTime: TimeInterval, endTime: TimeInterval)
    case subtitleBitmap(overlay: PGSBitmapOverlay?, clear: Bool, pts: TimeInterval)
    case playlistChanged
    case eof
    case error
}

public enum MediaBridge {
    private static func cString(from tuple: Any) -> String {
        let mirror = Mirror(reflecting: tuple)
        var bytes: [CChar] = []
        bytes.reserveCapacity(mirror.children.count)
        for child in mirror.children {
            if let c = child.value as? CChar {
                if c == 0 { break }
                bytes.append(c)
            }
        }
        bytes.append(0)
        return String(cString: bytes)
    }

    public static func makeCGImage(rgba: UnsafePointer<UInt8>, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let byteCount = width * height * 4
        let data = Data(bytes: rgba, count: byteCount)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public static func inspectBlurayDisc(path: String, keyfilePath: String?) throws -> BlurayDiscSummary {
        let normalizedPath = DiscDetector.normalizedBlurayRootPath(path)
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let bd = mb_bluray_open(normalizedPath, keyfilePath, &errBuf, errBuf.count) else {
            throw MediaBridgeError.openFailed(String(cString: errBuf))
        }
        defer { mb_bluray_close(bd) }

        var discInfo = MBDiscInfo()
        guard mb_bluray_get_disc_info(bd, &discInfo) else {
            throw MediaBridgeError.openFailed("블루레이 디스크 정보를 읽지 못했습니다.")
        }

        let titleCount = Int(mb_bluray_get_title_count(bd))
        var titles: [BlurayTitleSummary] = []
        titles.reserveCapacity(titleCount)

        for idx in 0..<titleCount {
            var ti = MBTitleInfo()
            guard mb_bluray_get_title_info(bd, Int32(idx), &ti) else { continue }

            let maxChapters = max(1, Int(ti.chapter_count))
            var rawChapters = [MBChapterInfo](repeating: MBChapterInfo(), count: maxChapters)
            let chapterCount = Int(mb_bluray_get_chapters(bd, Int32(idx), &rawChapters, Int32(maxChapters)))
            let chapters: [ChapterMark] = (0..<chapterCount).map { cIdx in
                ChapterMark(
                    index: Int(rawChapters[cIdx].index),
                    startTime: rawChapters[cIdx].start_seconds,
                    duration: rawChapters[cIdx].duration_seconds
                )
            }

            let primaryAudio = cString(from: ti.primary_audio_lang)
            let audioLangsStr = cString(from: ti.audio_langs)
            let audioLangs = audioLangsStr.isEmpty ? (primaryAudio.isEmpty ? [] : [primaryAudio]) : audioLangsStr.split(separator: ",").map(String.init)
            let subLangsStr = cString(from: ti.subtitle_langs)
            let subLangs = subLangsStr.isEmpty ? [] : subLangsStr.split(separator: ",").map(String.init)

            titles.append(BlurayTitleSummary(
                index: Int(ti.index),
                playlist: ti.playlist,
                duration: ti.duration_seconds,
                chapterCount: Int(ti.chapter_count),
                audioStreamCount: Int(ti.audio_stream_count),
                pgStreamCount: Int(ti.pg_stream_count),
                primaryAudioLanguage: primaryAudio,
                audioLanguages: audioLangs,
                subtitleLanguages: subLangs,
                chapters: chapters
            ))
        }

        return BlurayDiscSummary(
            path: normalizedPath,
            discName: cString(from: discInfo.disc_name),
            volumeID: cString(from: discInfo.volume_id),
            aacsDetected: discInfo.aacs_detected,
            aacsHandled: discInfo.aacs_handled,
            aacsErrorCode: Int(discInfo.aacs_error_code),
            bdplusDetected: discInfo.bdplus_detected,
            bdplusHandled: discInfo.bdplus_handled,
            topMenuSupported: discInfo.top_menu_supported,
            bdjDetected: discInfo.bdj_detected,
            mainTitleIndex: Int(discInfo.main_title_index),
            titles: titles
        )
    }

    /// Fast subtitle-only demux & decode for pre-translation.
    public static func extractSubtitleTrack(
        source: MediaSource,
        keyfilePath: String?,
        streamIndex: Int,
        onFrame: @escaping (_ progress: Double, _ frame: DecodedMediaFrame) -> Bool
    ) throws {
        final class Box {
            let handler: (Double, DecodedMediaFrame) -> Bool
            init(_ handler: @escaping (Double, DecodedMediaFrame) -> Bool) {
                self.handler = handler
            }
        }

        let box = Box(onFrame)
        let unmanaged = Unmanaged.passRetained(box)
        defer { unmanaged.release() }

        let cCallback: MBSubtitleExtractCallback = { userData, progress, framePtr in
            guard let userData else { return false }
            let box = Unmanaged<Box>.fromOpaque(userData).takeUnretainedValue()
            let raw = framePtr.pointee
            let decoded: DecodedMediaFrame
            switch raw.kind {
            case MB_FRAME_SUBTITLE_TEXT:
                let txt = raw.subtitle_text.map { String(cString: $0) } ?? ""
                decoded = .subtitleText(
                    text: txt,
                    startTime: raw.pts_seconds,
                    endTime: raw.subtitle_end_seconds
                )
            case MB_FRAME_SUBTITLE_BITMAP:
                if raw.bitmap_clear || raw.bitmap_rgba == nil {
                    decoded = .subtitleBitmap(overlay: nil, clear: true, pts: raw.pts_seconds)
                } else if let cgImg = MediaBridge.makeCGImage(
                    rgba: raw.bitmap_rgba!,
                    width: Int(raw.bitmap_width),
                    height: Int(raw.bitmap_height)
                ) {
                    let overlay = PGSBitmapOverlay(
                        image: cgImg,
                        rect: CGRect(
                            x: CGFloat(raw.bitmap_x),
                            y: CGFloat(raw.bitmap_y),
                            width: CGFloat(raw.bitmap_width),
                            height: CGFloat(raw.bitmap_height)
                        ),
                        canvasSize: CGSize(
                            width: CGFloat(max(1, raw.canvas_width)),
                            height: CGFloat(max(1, raw.canvas_height))
                        ),
                        startTime: raw.pts_seconds,
                        endTime: raw.subtitle_end_seconds
                    )
                    decoded = .subtitleBitmap(overlay: overlay, clear: false, pts: raw.pts_seconds)
                } else {
                    return true
                }
            default:
                // Progress / cancellation heartbeat frame (MB_FRAME_NONE)
                return box.handler(progress, .error)
            }
            return box.handler(progress, decoded)
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let ok: Bool
        switch source {
        case .file(let path):
            ok = mb_extract_subtitle_track_file(
                path,
                Int32(streamIndex),
                cCallback,
                unmanaged.toOpaque(),
                &errBuf,
                errBuf.count
            )
        case .bluray(let path, let titleIndex):
            ok = mb_extract_subtitle_track_bluray(
                DiscDetector.normalizedBlurayRootPath(path),
                keyfilePath,
                Int32(titleIndex),
                Int32(streamIndex),
                cCallback,
                unmanaged.toOpaque(),
                &errBuf,
                errBuf.count
            )
        }

        if !ok {
            let msg = String(cString: errBuf)
            if !msg.isEmpty {
                throw MediaBridgeError.openFailed(msg)
            }
        }
    }

    /// Fast audio-only extraction to 16kHz Mono 16-bit PCM WAV (for Whisper Speech-to-Text).
    public static func extractAudioToWAV(
        source: MediaSource,
        keyfilePath: String?,
        streamIndex: Int,
        outputURL: URL,
        maxSeconds: TimeInterval = 0,
        onProgress: @escaping (_ progress: Double) -> Bool
    ) throws {
        final class ProgressBox {
            let handler: (Double) -> Bool
            init(_ handler: @escaping (Double) -> Bool) { self.handler = handler }
        }

        let box = ProgressBox(onProgress)
        let unmanaged = Unmanaged.passRetained(box)
        defer { unmanaged.release() }

        let cCallback: MBProgressCallback = { userData, progress in
            guard let userData else { return false }
            let box = Unmanaged<ProgressBox>.fromOpaque(userData).takeUnretainedValue()
            return box.handler(progress)
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let ok: Bool
        switch source {
        case .file(let path):
            ok = mb_extract_audio_wav_file(
                path,
                Int32(streamIndex),
                outputURL.path,
                maxSeconds,
                cCallback,
                unmanaged.toOpaque(),
                &errBuf,
                errBuf.count
            )
        case .bluray(let path, let titleIndex):
            ok = mb_extract_audio_wav_bluray(
                DiscDetector.normalizedBlurayRootPath(path),
                keyfilePath,
                Int32(titleIndex),
                Int32(streamIndex),
                outputURL.path,
                maxSeconds,
                cCallback,
                unmanaged.toOpaque(),
                &errBuf,
                errBuf.count
            )
        }

        if !ok {
            let msg = String(cString: errBuf)
            if !msg.isEmpty {
                throw MediaBridgeError.openFailed(msg)
            }
        }
    }
}

public final class NativeMediaSession: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSLock()

    public private(set) var duration: TimeInterval
    public private(set) var fps: Double
    public private(set) var videoWidth: Int
    public private(set) var videoHeight: Int
    public private(set) var streams: [MediaStreamInfo]
    public let isMenuMode: Bool

    public init(source: MediaSource, keyfilePath: String?, enableHardwareDecode: Bool, menuMode: Bool = false) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        let session: OpaquePointer?
        switch source {
        case .file(let path):
            session = mb_session_open_file(path, enableHardwareDecode, &errBuf, errBuf.count)
        case .bluray(let path, let titleIndex):
            let normalized = DiscDetector.normalizedBlurayRootPath(path)
            if menuMode {
                session = mb_session_open_bluray_menu(
                    normalized,
                    keyfilePath,
                    enableHardwareDecode,
                    &errBuf,
                    errBuf.count
                )
            } else {
                session = mb_session_open_bluray_title(
                    normalized,
                    keyfilePath,
                    Int32(titleIndex),
                    enableHardwareDecode,
                    &errBuf,
                    errBuf.count
                )
            }
        }

        guard let session else {
            throw MediaBridgeError.openFailed(String(cString: errBuf))
        }

        self.handle = session
        self.isMenuMode = mb_session_is_menu_mode(session)
        self.duration = mb_session_get_duration(session)
        self.fps = mb_session_get_fps(session)
        self.videoWidth = Int(mb_session_get_video_width(session))
        self.videoHeight = Int(mb_session_get_video_height(session))
        self.streams = Self.readStreams(from: session)
    }

    public func refreshMetadata() {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return }
        self.duration = mb_session_get_duration(h)
        self.fps = mb_session_get_fps(h)
        let w = Int(mb_session_get_video_width(h))
        let hgt = Int(mb_session_get_video_height(h))
        if w > 0 && hgt > 0 {
            self.videoWidth = w
            self.videoHeight = hgt
        }
        self.streams = Self.readStreams(from: h)
    }

    private static func readStreams(from session: OpaquePointer) -> [MediaStreamInfo] {
        let count = Int(mb_session_get_stream_count(session))
        var list: [MediaStreamInfo] = []
        list.reserveCapacity(count)

        for i in 0..<count {
            var info = MBStreamInfo()
            if mb_session_get_stream_info(session, Int32(i), &info) {
                let kind: MediaStreamKind
                switch info.kind {
                case MB_STREAM_VIDEO: kind = .video
                case MB_STREAM_AUDIO: kind = .audio
                case MB_STREAM_SUBTITLE_BITMAP: kind = .subtitleBitmap
                default: kind = .subtitleText
                }

                list.append(MediaStreamInfo(
                    streamIndex: Int(info.stream_index),
                    pid: Int(info.pid),
                    kind: kind,
                    language: Self.tupleToString(info.language),
                    title: Self.tupleToString(info.title),
                    codecName: Self.tupleToString(info.codec_name),
                    width: Int(info.width),
                    height: Int(info.height),
                    channels: Int(info.channels),
                    sampleRate: Int(info.sample_rate),
                    isDefault: info.is_default,
                    isForced: info.is_forced
                ))
            }
        }
        return list
    }

    public func requestStop() {
        // Lock-free atomic stop flag so nav read loop wakes immediately without waiting for `lock`
        if let h = handle {
            mb_session_request_stop(h)
        }
    }

    public var isMenuVisible: Bool {
        guard let h = handle else { return false }
        return mb_session_is_menu_visible(h)
    }

    public var isPopupAvailable: Bool {
        guard let h = handle else { return false }
        return mb_session_is_popup_available(h)
    }

    public var currentPlaylist: Int {
        guard let h = handle else { return -1 }
        return Int(mb_session_get_current_playlist(h))
    }

    @discardableResult
    public func sendMenuKey(_ key: BlurayMenuKey) -> Bool {
        guard let h = handle else { return false }
        return mb_session_send_menu_key(h, MBMenuKey(rawValue: UInt32(key.rawValue)))
    }

    @discardableResult
    public func menuMouseMove(x: Int, y: Int) -> Bool {
        guard let h = handle else { return false }
        return mb_session_menu_mouse_move(h, Int32(x), Int32(y))
    }

    @discardableResult
    public func menuMouseClick(x: Int, y: Int) -> Bool {
        guard let h = handle else { return false }
        return mb_session_menu_mouse_click(h, Int32(x), Int32(y))
    }

    @discardableResult
    public func callTopMenu() -> Bool {
        guard let h = handle else { return false }
        return mb_session_call_top_menu(h)
    }

    /// Returns `(image, isVisible)` if the HDMV IG menu overlay changed since the last poll; `nil` if unchanged.
    public func pollMenuOverlay() -> (CGImage?, Bool)? {
        guard let h = handle else { return nil }
        var rgbaPtr: UnsafeMutablePointer<UInt8>?
        var w: Int32 = 0
        var hgt: Int32 = 0
        var visible: Bool = false
        guard mb_session_poll_menu_overlay(h, &rgbaPtr, &w, &hgt, &visible) else {
            return nil
        }
        defer {
            if let ptr = rgbaPtr { free(ptr) }
        }
        if visible, let ptr = rgbaPtr, w > 0, hgt > 0 {
            let img = MediaBridge.makeCGImage(rgba: ptr, width: Int(w), height: Int(hgt))
            return (img, true)
        }
        return (nil, false)
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let h = handle {
            mb_session_close(h)
            handle = nil
        }
    }

    public var activeAudioStreamIndex: Int {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return -1 }
        return Int(mb_session_get_active_audio_stream(h))
    }

    public var activeSubtitleStreamIndex: Int {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return -1 }
        return Int(mb_session_get_active_subtitle_stream(h))
    }

    @discardableResult
    public func selectAudioStream(_ streamIndex: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return false }
        return mb_session_select_audio_stream(h, Int32(streamIndex))
    }

    @discardableResult
    public func selectSubtitleStream(_ streamIndex: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return false }
        return mb_session_select_subtitle_stream(h, Int32(streamIndex))
    }

    @discardableResult
    public func seek(to seconds: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return false }
        return mb_session_seek(h, seconds)
    }

    public func readNextFrame() -> DecodedMediaFrame {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else { return .eof }

        var raw = MBDecodedFrame()
        let kind = mb_session_read_next_frame(h, &raw)
        defer { mb_frame_release(&raw) }

        switch kind {
        case MB_FRAME_VIDEO:
            guard let pb = raw.pixel_buffer else { return .error }
            // Retain pixelBuffer beyond mb_frame_release
            let retained: CVPixelBuffer = pb.takeUnretainedValue()
            return .video(
                pixelBuffer: retained,
                pts: raw.pts_seconds,
                duration: raw.duration_seconds,
                width: Int(raw.video_width),
                height: Int(raw.video_height)
            )
        case MB_FRAME_AUDIO:
            guard let samplesPtr = raw.audio_samples, raw.audio_frame_count > 0 else { return .error }
            let totalFloats = Int(raw.audio_frame_count) * Int(raw.audio_channels)
            let buffer = Array(UnsafeBufferPointer(start: samplesPtr, count: totalFloats))
            return .audio(
                samples: buffer,
                frameCount: Int(raw.audio_frame_count),
                channels: Int(raw.audio_channels),
                sampleRate: Int(raw.audio_sample_rate),
                pts: raw.pts_seconds,
                duration: raw.duration_seconds
            )
        case MB_FRAME_SUBTITLE_TEXT:
            let text = raw.subtitle_text.map { String(cString: $0) } ?? ""
            return .subtitleText(
                text: text,
                startTime: raw.pts_seconds,
                endTime: raw.subtitle_end_seconds
            )
        case MB_FRAME_SUBTITLE_BITMAP:
            if raw.bitmap_clear || raw.bitmap_rgba == nil {
                return .subtitleBitmap(overlay: nil, clear: true, pts: raw.pts_seconds)
            }
            let cgImage = MediaBridge.makeCGImage(
                rgba: raw.bitmap_rgba!,
                width: Int(raw.bitmap_width),
                height: Int(raw.bitmap_height)
            )
            let overlay = cgImage.map {
                PGSBitmapOverlay(
                    image: $0,
                    rect: CGRect(
                        x: CGFloat(raw.bitmap_x),
                        y: CGFloat(raw.bitmap_y),
                        width: CGFloat(raw.bitmap_width),
                        height: CGFloat(raw.bitmap_height)
                    ),
                    canvasSize: CGSize(
                        width: CGFloat(max(1, raw.canvas_width)),
                        height: CGFloat(max(1, raw.canvas_height))
                    ),
                    startTime: raw.pts_seconds,
                    endTime: raw.subtitle_end_seconds
                )
            }
            return .subtitleBitmap(overlay: overlay, clear: false, pts: raw.pts_seconds)
        case MB_FRAME_PLAYLIST_CHANGED:
            return .playlistChanged
        case MB_FRAME_EOF:
            return .eof
        default:
            return .error
        }
    }

    private static func tupleToString(_ tuple: Any) -> String {
        let mirror = Mirror(reflecting: tuple)
        var bytes: [CChar] = []
        bytes.reserveCapacity(mirror.children.count + 1)
        for child in mirror.children {
            if let c = child.value as? CChar {
                if c == 0 { break }
                bytes.append(c)
            }
        }
        bytes.append(0)
        return String(cString: bytes)
    }
}

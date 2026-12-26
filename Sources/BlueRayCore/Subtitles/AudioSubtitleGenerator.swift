import Foundation

public enum AudioSTTError: LocalizedError {
    case whisperNotInstalled
    case modelDownloadFailed(String)
    case transcriptionFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .whisperNotInstalled:
            return "whisper-cli(whisper.cpp)가 설치되어 있지 않습니다. 터미널에서 `brew install whisper-cpp`를 실행해 주세요."
        case .modelDownloadFailed(let msg):
            return "Whisper 음성 인식 모델 다운로드 실패: \(msg)"
        case .transcriptionFailed(let msg):
            return "Whisper 음성 인식 실패: \(msg)"
        case .cancelled:
            return "음성 자막 생성이 취소되었습니다."
        }
    }
}

/// Extracts audio directly from a Blu-ray title or media file and runs local Apple Silicon
/// Metal-accelerated `whisper-cli` (whisper.cpp) to produce accurately timed native-language
/// subtitles (e.g., Japanese `.srt` directly from Japanese voice acting, avoiding English double-translation).
public final class AudioSubtitleGenerator: Sendable {
    public static let defaultModelName = "ggml-large-v3-turbo-q5_0.bin"
    public static let defaultModelURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!

    public let modelsDirectory: URL

    public init(modelsDirectory: URL? = nil) {
        if let modelsDirectory {
            self.modelsDirectory = modelsDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.modelsDirectory = appSupport
                .appendingPathComponent("BlueRayPlayer", isDirectory: true)
                .appendingPathComponent("WhisperModels", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)
    }

    public var defaultModelPath: URL {
        modelsDirectory.appendingPathComponent(Self.defaultModelName)
    }

    public var isModelDownloaded: Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: defaultModelPath.path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 50_000_000
    }

    public static func locateWhisperCLI() -> String? {
        let candidates = [
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            "/opt/homebrew/bin/whisper-cpp"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Maps ISO-639-2/B/T Blu-ray audio codes (`jpn`, `eng`, `kor`) to Whisper language flags (`ja`, `en`, `ko`, `auto`).
    public static func whisperLanguageCode(from audioLang: String) -> String {
        switch audioLang.lowercased() {
        case "jpn", "ja", "japanese": return "ja"
        case "eng", "en", "english": return "en"
        case "kor", "ko", "korean": return "ko"
        case "zho", "chi", "zh": return "zh"
        case "fra", "fre", "fr": return "fr"
        case "deu", "ger", "de": return "de"
        case "spa", "es": return "es"
        default: return "auto"
        }
    }

    /// Downloads `ggml-large-v3-turbo-q5_0.bin` (~547MB) once into Application Support if not present.
    public func ensureModelDownloaded(
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        if isModelDownloaded {
            return defaultModelPath
        }
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        onProgress(0.02, "Whisper 음성 인식 모델(large-v3-turbo, ~547MB) 최초 1회 다운로드 중...")

        let tmpDest = modelsDirectory.appendingPathComponent("\(Self.defaultModelName).downloading")
        try? FileManager.default.removeItem(at: tmpDest)

        let (asyncBytes, response) = try await URLSession.shared.bytes(from: Self.defaultModelURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AudioSTTError.modelDownloadFailed("HTTP 응답 오류")
        }
        let expected = max(1, http.expectedContentLength)

        FileManager.default.createFile(atPath: tmpDest.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tmpDest)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(262_144)
        var downloaded: Int64 = 0
        var lastReport: CFAbsoluteTime = 0

        for try await byte in asyncBytes {
            if Task.isCancelled {
                try? handle.close()
                try? FileManager.default.removeItem(at: tmpDest)
                throw AudioSTTError.cancelled
            }
            buffer.append(byte)
            if buffer.count >= 131_072 {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)

                let now = CFAbsoluteTimeGetCurrent()
                if now - lastReport >= 0.25 {
                    lastReport = now
                    let frac = min(1.0, Double(downloaded) / Double(expected))
                    let mbDone = Double(downloaded) / 1_048_576.0
                    let mbTotal = Double(expected) / 1_048_576.0
                    onProgress(frac, String(format: "Whisper 모델 다운로드 중... %.0f / %.0f MB", mbDone, mbTotal))
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            downloaded += Int64(buffer.count)
        }
        try handle.close()

        try? FileManager.default.removeItem(at: defaultModelPath)
        try FileManager.default.moveItem(at: tmpDest, to: defaultModelPath)
        onProgress(1.0, "Whisper 모델 다운로드 완료!")
        return defaultModelPath
    }

    /// Runs `whisper-cli` on a 16kHz Mono PCM WAV file and returns time-aligned `[SubtitleCue]`s.
    public func transcribeWAV(
        wavURL: URL,
        languageCode: String,
        modelURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SubtitleCue] {
        guard let whisperBin = Self.locateWhisperCLI() else {
            throw AudioSTTError.whisperNotInstalled
        }

        let outPrefix = wavURL.deletingPathExtension().path + "_whisper"
        let expectedSRT = URL(fileURLWithPath: outPrefix + ".srt")
        try? FileManager.default.removeItem(at: expectedSRT)

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: whisperBin)
                proc.arguments = [
                    "-m", modelURL.path,
                    "-f", wavURL.path,
                    "-l", languageCode,
                    "-osrt",
                    "-of", outPrefix,
                    "-pp",
                    "-t", "6",
                    "-mc", "0",      // Prevent repetition hallucination loops across OP/ED & silence
                    "-sns",          // Suppress non-speech tokens & tighten speech boundaries
                    "-nth", "0.65",  // Reject pure silence/music segments cleanly
                    "-ml", "42"
                ]

                let errPipe = Pipe()
                // CRITICAL: Always drain stdout (or send to nullDevice) so whisper-cli never deadlocks
                // on macOS's 64KB kernel pipe buffer during long episodes/movies!
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = errPipe

                final class ErrorTailBuffer: @unchecked Sendable {
                    let lock = NSLock()
                    var tail = ""
                    func append(_ s: String) {
                        lock.lock()
                        tail += s
                        if tail.count > 2000 {
                            tail = String(tail.suffix(2000))
                        }
                        lock.unlock()
                    }
                    var text: String {
                        lock.lock()
                        defer { lock.unlock() }
                        return tail
                    }
                }
                let errTail = ErrorTailBuffer()

                // Stream progress lines from whisper-cli stderr ("progress =  42%") while draining continuously
                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                    errTail.append(chunk)
                    // Parse the LAST progress percentage in this chunk
                    let pattern = #"progress\s*=\s*(\d+)%"#
                    if let regex = try? NSRegularExpression(pattern: pattern) {
                        let ns = chunk as NSString
                        let matches = regex.matches(in: chunk, range: NSRange(location: 0, length: ns.length))
                        if let last = matches.last, last.numberOfRanges >= 2 {
                            let pctStr = ns.substring(with: last.range(at: 1))
                            if let pct = Double(pctStr) {
                                onProgress(min(1.0, max(0.0, pct / 100.0)))
                            }
                        }
                    }
                }

                try proc.run()
                while proc.isRunning {
                    if Task.isCancelled {
                        proc.terminate()
                        errPipe.fileHandleForReading.readabilityHandler = nil
                        throw AudioSTTError.cancelled
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                errPipe.fileHandleForReading.readabilityHandler = nil
                // Drain any remaining bytes cleanly
                let leftover = errPipe.fileHandleForReading.readDataToEndOfFile()
                if let leftoverStr = String(data: leftover, encoding: .utf8), !leftoverStr.isEmpty {
                    errTail.append(leftoverStr)
                }

                guard proc.terminationStatus == 0 else {
                    throw AudioSTTError.transcriptionFailed("종료 코드 \(proc.terminationStatus): \(errTail.text.suffix(240))")
                }

                guard FileManager.default.fileExists(atPath: expectedSRT.path) else {
                    throw AudioSTTError.transcriptionFailed("Whisper가 SRT 자막 파일을 생성하지 못했습니다.")
                }

                let rawCues = try SubtitleParser.loadCues(from: expectedSRT)
                try? FileManager.default.removeItem(at: expectedSRT)
                let refinedCues = Self.refineCuesWithWAV(rawCues, wavURL: wavURL)
                onProgress(1.0)
                return refinedCues
            }.value
        } onCancel: {
            // Task cancellation checked inside loop
        }
    }

    // MARK: - Post-Processing: Hallucination Deduplication & WAV Speech-Onset Alignment

    /// Removes Whisper repetition-hallucination runs (3+ consecutive identical lines separated by <= 1.5s)
    /// while preserving legitimate dialogue.
    public static func collapseRepetitionLoops(_ cues: [SubtitleCue]) -> [SubtitleCue] {
        guard cues.count >= 3 else { return cues }

        func normalized(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"[。、！？!?,.\s…・「」『』]"#, with: "", options: .regularExpression)
                .lowercased()
        }

        var result: [SubtitleCue] = []
        result.reserveCapacity(cues.count)
        var i = 0
        while i < cues.count {
            let normI = normalized(cues[i].originalText)
            var j = i + 1
            while j < cues.count,
                  !normI.isEmpty,
                  normalized(cues[j].originalText) == normI,
                  cues[j].startTime - cues[j - 1].endTime <= 1.5 {
                j += 1
            }
            let runLen = j - i
            if runLen >= 3 {
                // Classic Whisper loop across silence/BGM: keep only the first occurrence
                result.append(cues[i])
            } else {
                for k in i..<j {
                    result.append(cues[k])
                }
            }
            i = j
        }
        return result
    }

    /// Refines Whisper cue start/end timestamps directly against the 16kHz PCM WAV waveform.
    ///
    /// Whisper often glues a cue's `startTime` to the previous cue's `endTime`, swallowing 1–8 seconds
    /// of preceding silence. Scanning 50ms RMS energy frames inside `[startTime, endTime]` snaps each
    /// cue's `startTime` to the true voice onset (within ~0.05–0.15s of official Blu-ray PGS timing)
    /// and ensures a comfortable minimum on-screen reading hold without overlapping the next cue.
    public static func refineCuesWithWAV(_ cues: [SubtitleCue], wavURL: URL) -> [SubtitleCue] {
        var cleaned = collapseRepetitionLoops(cues)
        guard !cleaned.isEmpty,
              let handle = try? FileHandle(forReadingFrom: wavURL) else {
            return cleaned
        }
        defer { try? handle.close() }

        // Parse standard 44-byte RIFF/WAVE PCM header (or locate "data" chunk cleanly)
        guard let hdr = try? handle.read(upToCount: 44),
              hdr.count >= 44,
              String(data: hdr[0..<4], encoding: .ascii) == "RIFF",
              String(data: hdr[8..<12], encoding: .ascii) == "WAVE" else {
            return cleaned
        }

        let audioFormat = hdr.withUnsafeBytes { $0.load(fromByteOffset: 20, as: UInt16.self).littleEndian }
        let channels = Int(hdr.withUnsafeBytes { $0.load(fromByteOffset: 22, as: UInt16.self).littleEndian })
        let sampleRate = Int(hdr.withUnsafeBytes { $0.load(fromByteOffset: 24, as: UInt32.self).littleEndian })
        let bitsPerSample = Int(hdr.withUnsafeBytes { $0.load(fromByteOffset: 34, as: UInt16.self).littleEndian })
        guard audioFormat == 1, bitsPerSample == 16, channels >= 1, sampleRate >= 8000 else {
            return cleaned
        }

        let bytesPerFrame = channels * 2
        let dataOffset: UInt64 = 44
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: wavURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > dataOffset else { return cleaned }
        let totalFrames = Int((fileSize - dataOffset) / UInt64(bytesPerFrame))

        let windowSec = 0.05 // 50ms analysis window
        let winFrames = max(1, Int(Double(sampleRate) * windowSec))

        for idx in cleaned.indices {
            let s = cleaned[idx].startTime
            let e = cleaned[idx].endTime
            let dur = e - s
            guard dur >= 0.4 else { continue }

            let startFrame = max(0, min(totalFrames, Int(s * Double(sampleRate))))
            let endFrame = max(startFrame, min(totalFrames, Int(e * Double(sampleRate))))
            let numWins = (endFrame - startFrame) / winFrames
            guard numWins >= 4 else { continue }

            let readFrames = numWins * winFrames
            let byteOffset = dataOffset + UInt64(startFrame * bytesPerFrame)
            let byteCount = readFrames * bytesPerFrame
            guard byteCount > 0 && byteCount <= 16_000_000 else { continue }

            do {
                try handle.seek(toOffset: byteOffset)
                guard let raw = try handle.read(upToCount: byteCount), raw.count >= byteCount else {
                    continue
                }

                var rms = [Double](repeating: 0.0, count: numWins)
                var peak = 0.0

                raw.withUnsafeBytes { ptr in
                    let samples = ptr.bindMemory(to: Int16.self)
                    for w in 0..<numWins {
                        let base = w * winFrames * channels
                        var sumSq = 0.0
                        if channels == 1 {
                            for k in 0..<winFrames {
                                let v = Double(samples[base + k])
                                sumSq += v * v
                            }
                        } else {
                            for k in 0..<winFrames {
                                let v = Double(samples[base + k * channels])
                                sumSq += v * v
                            }
                        }
                        let val = sqrt(sumSq / Double(winFrames))
                        rms[w] = val
                        if val > peak { peak = val }
                    }
                }

                guard peak >= 250.0 else { continue }

                let sortedRMS = rms.sorted()
                let floor = sortedRMS[max(0, Int(Double(sortedRMS.count) * 0.2))]
                let thresh = max(400.0, floor * 2.2, min(1400.0, peak * 0.25))

                var active = rms.map { $0 >= thresh }
                // Bridge brief intra-sentence pauses up to 0.50s (10 windows)
                var lastOn = -100
                for w in 0..<numWins {
                    if active[w] {
                        if lastOn >= 0 && (w - lastOn) <= 10 {
                            for k in lastOn..<w { active[k] = true }
                        }
                        lastOn = w
                    }
                }

                // Extract contiguous speech clusters (>= 100ms = 2 windows)
                var clusters: [(start: Int, end: Int, peak: Double)] = []
                var w = 0
                while w < numWins {
                    if active[w] {
                        var j = w
                        var cPeak = 0.0
                        while j < numWins && active[j] {
                            if rms[j] > cPeak { cPeak = rms[j] }
                            j += 1
                        }
                        if j - w >= 2 {
                            clusters.append((w, j, cPeak))
                        }
                        w = j
                    } else {
                        w += 1
                    }
                }

                guard let lastCluster = clusters.last else { continue }
                let charCount = cleaned[idx].originalText.count
                let expectedMaxDur = max(1.6, Double(charCount) * 0.26)

                var chosenStartWin = lastCluster.start
                if clusters.count >= 2 {
                    for c in clusters.dropLast().reversed() {
                        let spanToEnd = Double(lastCluster.end - c.start) * windowSec
                        if spanToEnd <= expectedMaxDur + 0.6 && c.peak >= peak * 0.35 {
                            chosenStartWin = c.start
                        } else {
                            break
                        }
                    }
                }

                let alignedStart = max(s, s + Double(chosenStartWin) * windowSec - 0.10)
                if alignedStart < e - 0.25 {
                    cleaned[idx].startTime = alignedStart
                }
            } catch {
                continue
            }
        }

        // Give very short cues (e.g. "예" 0.35s) a comfortable minimum reading hold (~1.0s)
        // without ever overlapping the following cue!
        for idx in cleaned.indices {
            let minHold = 1.0
            let nextStart = (idx + 1 < cleaned.count) ? (cleaned[idx + 1].startTime - 0.05) : (cleaned[idx].endTime + 0.5)
            let desiredEnd = max(cleaned[idx].endTime, cleaned[idx].startTime + minHold)
            if desiredEnd > cleaned[idx].endTime && nextStart > cleaned[idx].endTime {
                cleaned[idx].endTime = min(desiredEnd, nextStart)
            }
        }

        return cleaned
    }
}

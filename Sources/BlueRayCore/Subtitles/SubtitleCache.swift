import Foundation
import CryptoKit

public struct TranslatedCacheDocument: Codable, Sendable {
    public var isComplete: Bool
    public var mediaTitle: String
    public var updatedAt: Date
    public var syncRefined: Bool?
    public var cues: [SubtitleCue]

    public init(
        isComplete: Bool,
        mediaTitle: String = "",
        updatedAt: Date = Date(),
        syncRefined: Bool? = nil,
        cues: [SubtitleCue]
    ) {
        self.isComplete = isComplete
        self.mediaTitle = mediaTitle
        self.updatedAt = updatedAt
        self.syncRefined = syncRefined
        self.cues = cues
    }
}

public final class SubtitleCache: Sendable {
    public static let shared = SubtitleCache()

    public let cacheDirectory: URL
    public let audioCacheDirectory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.cacheDirectory = directory
            self.audioCacheDirectory = directory.appendingPathComponent("AudioCache", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let root = appSupport.appendingPathComponent("BlueRayPlayer", isDirectory: true)
            self.cacheDirectory = root.appendingPathComponent("SubtitleCache", isDirectory: true)
            self.audioCacheDirectory = root.appendingPathComponent("AudioCache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: audioCacheDirectory, withIntermediateDirectories: true)
    }

    public func extractedAudioWAVURL(for source: MediaSource, audioStreamIndex: Int) -> URL {
        audioCacheDirectory.appendingPathComponent("\(mediaCacheKey(for: source))_s\(audioStreamIndex).wav")
    }

    /// Finds any already-extracted WAV file for this media source (regardless of audio stream index).
    public func existingAudioWAVURL(for source: MediaSource) -> URL? {
        let prefix = "\(mediaCacheKey(for: source))_s"
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: audioCacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else {
            return nil
        }
        return files.first { url in
            url.pathExtension.lowercased() == "wav" && url.lastPathComponent.hasPrefix(prefix)
        }
    }

    public func whisperRawSRTURL(for source: MediaSource, audioStreamIndex: Int, language: String) -> URL {
        audioCacheDirectory.appendingPathComponent("\(mediaCacheKey(for: source))_s\(audioStreamIndex).whisper.v2.\(language).srt")
    }

    public func mediaCacheKey(for source: MediaSource) -> String {
        let raw: String
        switch source {
        case .bluray(let path, let titleIndex):
            raw = "bluray::\(path)::title\(titleIndex)"
        case .file(let path):
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
            let name = URL(fileURLWithPath: path).lastPathComponent
            raw = "file::\(name)::\(size)"
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    public func translatedSRTURL(for source: MediaSource) -> URL {
        cacheDirectory.appendingPathComponent("\(mediaCacheKey(for: source)).translated.ko.srt")
    }

    public func translatedJSONURL(for source: MediaSource) -> URL {
        cacheDirectory.appendingPathComponent("\(mediaCacheKey(for: source)).translated.ko.json")
    }

    public func onlineSubtitleURL(for source: MediaSource, fileID: Int, language: String) -> URL {
        cacheDirectory.appendingPathComponent("\(mediaCacheKey(for: source)).online.\(language).\(fileID).srt")
    }

    @discardableResult
    public func saveTranslatedCues(
        _ cues: [SubtitleCue],
        for source: MediaSource,
        mediaTitle: String = "",
        isComplete: Bool = true,
        syncRefined: Bool? = nil
    ) throws -> URL {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let sortedCues = cues.sorted { $0.startTime < $1.startTime }
        let doc = TranslatedCacheDocument(
            isComplete: isComplete,
            mediaTitle: mediaTitle,
            updatedAt: Date(),
            syncRefined: syncRefined,
            cues: sortedCues
        )

        let jsonURL = translatedJSONURL(for: source)
        let data = try JSONEncoder().encode(doc)
        try data.write(to: jsonURL, options: .atomic)

        let srtURL = translatedSRTURL(for: source)
        let srt = SubtitleParser.serializeSRT(sortedCues, preferTranslated: true, bilingual: false)
        try srt.write(to: srtURL, atomically: true, encoding: .utf8)
        return srtURL
    }

    public func loadTranslatedDocument(for source: MediaSource) -> (TranslatedCacheDocument, URL)? {
        let jsonURL = translatedJSONURL(for: source)
        let srtURL = translatedSRTURL(for: source)

        if FileManager.default.fileExists(atPath: jsonURL.path),
           let data = try? Data(contentsOf: jsonURL) {
            if let doc = try? JSONDecoder().decode(TranslatedCacheDocument.self, from: data),
               !doc.cues.isEmpty {
                return (doc, srtURL)
            }
            // Backwards compatibility with legacy [SubtitleCue] JSON format
            if let legacyCues = try? JSONDecoder().decode([SubtitleCue].self, from: data),
               !legacyCues.isEmpty {
                let doc = TranslatedCacheDocument(isComplete: true, cues: legacyCues)
                return (doc, srtURL)
            }
        }

        if FileManager.default.fileExists(atPath: srtURL.path),
           let cues = try? SubtitleParser.loadCues(from: srtURL),
           !cues.isEmpty {
            let mapped = cues.map {
                SubtitleCue(startTime: $0.startTime, endTime: $0.endTime, originalText: $0.originalText, translatedText: $0.originalText)
            }
            let doc = TranslatedCacheDocument(isComplete: true, cues: mapped)
            return (doc, srtURL)
        }

        return nil
    }

    public func loadTranslatedCues(for source: MediaSource) -> ([SubtitleCue], URL)? {
        guard let (doc, url) = loadTranslatedDocument(for: source) else { return nil }
        return (doc.cues, url)
    }

    public func clearTranslatedCache(for source: MediaSource) {
        try? FileManager.default.removeItem(at: translatedJSONURL(for: source))
        try? FileManager.default.removeItem(at: translatedSRTURL(for: source))
    }

    public func cachedOnlineSubtitles(for source: MediaSource) -> [URL] {
        let prefix = "\(mediaCacheKey(for: source)).online."
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }
        return files.filter { $0.lastPathComponent.hasPrefix(prefix) }
    }

    /// Discovers external sidecar subtitle files (.srt, .ass, .vtt, .smi) next to a video file.
    public func discoverSidecarSubtitles(for source: MediaSource) -> [URL] {
        guard case .file(let path) = source else { return [] }
        let videoURL = URL(fileURLWithPath: path)
        let dir = videoURL.deletingLastPathComponent()
        let baseName = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let supportedExts: Set<String> = ["srt", "ass", "ssa", "vtt", "smi", "sami"]

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return contents.filter { url in
            let ext = url.pathExtension.lowercased()
            guard supportedExts.contains(ext) else { return false }
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            return name == baseName || name.hasPrefix(baseName + ".") || name.hasPrefix(baseName + "_")
        }.sorted { lhs, rhs in
            // Prioritize Korean sidecar files first
            let lKo = lhs.lastPathComponent.lowercased().contains("ko")
            let rKo = rhs.lastPathComponent.lowercased().contains("ko")
            if lKo != rKo { return lKo }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
    }
}

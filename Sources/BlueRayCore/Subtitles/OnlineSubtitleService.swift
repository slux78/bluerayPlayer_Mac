import Foundation

public enum OnlineSubtitleError: LocalizedError {
    case missingAPIKey
    case invalidResponse(String)
    case httpError(Int, String)
    case downloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "OpenSubtitles API 키가 설정되지 않았습니다. 설정(⌘,) > 온라인 자막에서 무료 API 키를 입력해 주세요."
        case .invalidResponse(let msg), .downloadFailed(let msg):
            return msg
        case .httpError(let code, let body):
            return "OpenSubtitles 요청 실패 (HTTP \(code)): \(body)"
        }
    }
}

/// Client for OpenSubtitles.com REST API v1 (supports hash matching, title search, and download).
public actor OnlineSubtitleService {
    private let session: URLSession
    private let baseURL = "https://api.opensubtitles.com/api/v1"
    private let userAgent = "BlueRayPlayerMac v1.0"
    private var cachedAuthToken: String?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - OpenSubtitles 64-bit Movie Hash (OSDbHash)

    /// Computes standard OpenSubtitles 64-bit hash: fileSize + sum of uint64s in first 64KB + last 64KB.
    public static func computeOpenSubtitlesHash(for fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize >= 131072 else {
            return nil
        }

        let chunkSize = 65536
        var hash: UInt64 = fileSize

        if let head = try? handle.read(upToCount: chunkSize), head.count == chunkSize {
            hash = addChunk(head, to: hash)
        } else {
            return nil
        }

        do {
            try handle.seek(toOffset: fileSize - UInt64(chunkSize))
            if let tail = try handle.read(upToCount: chunkSize), tail.count == chunkSize {
                hash = addChunk(tail, to: hash)
            } else {
                return nil
            }
        } catch {
            return nil
        }

        return String(format: "%016llx", hash)
    }

    private static func addChunk(_ data: Data, to initial: UInt64) -> UInt64 {
        var hash = initial
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt64.self)
            for i in 0..<ptr.count {
                hash = hash &+ UInt64(littleEndian: ptr[i])
            }
        }
        return hash
    }

    /// Cleans Blu-ray volume IDs or rip filenames into a clean movie title + optional year.
    /// Example: "THE_DARK_KNIGHT_2008_1080P_BLURAY_REMUX" -> ("The Dark Knight", 2008)
    public static func parseQueryAndYear(from rawTitle: String) -> (query: String, year: Int?) {
        var s = rawTitle
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        var extractedYear: Int?
        if let yearRegex = try? NSRegularExpression(pattern: #"\b(19\d{2}|20\d{2})\b"#) {
            let ns = s as NSString
            if let match = yearRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
                extractedYear = Int(ns.substring(with: match.range(at: 1)))
                // Trim release tags that follow the year
                s = ns.substring(to: match.range.location)
            }
        }

        let junkTokens = [
            "1080p", "2160p", "720p", "4k", "uhd", "bluray", "blu-ray", "bdrip", "bdremux",
            "remux", "x264", "x265", "h264", "h265", "hevc", "avc", "dts", "dtshd", "truehd",
            "atmos", "ac3", "aac", "hdr", "hdr10", "dv", "disc1", "disc2", "bdmv"
        ]
        let words = s.split(separator: " ").map(String.init).filter { token in
            !junkTokens.contains(token.lowercased())
        }
        let cleaned = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty ? rawTitle : cleaned, extractedYear)
    }

    // MARK: - Search

    public func searchSubtitles(
        query: String,
        year: Int? = nil,
        movieHash: String? = nil,
        languages: [String] = ["ko"],
        apiKey: String
    ) async throws -> [OnlineSubtitleResult] {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw OnlineSubtitleError.missingAPIKey
        }

        var components = URLComponents(string: "\(baseURL)/subtitles")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "languages", value: languages.joined(separator: ",")),
            URLQueryItem(name: "order_by", value: "download_count"),
            URLQueryItem(name: "order_direction", value: "desc")
        ]
        if let movieHash, !movieHash.isEmpty {
            items.append(URLQueryItem(name: "moviehash", value: movieHash))
        }
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQuery.isEmpty {
            items.append(URLQueryItem(name: "query", value: cleanQuery))
        }
        if let year {
            items.append(URLQueryItem(name: "year", value: String(year)))
        }
        components.queryItems = items

        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue(trimmedKey, forHTTPHeaderField: "Api-Key")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OnlineSubtitleError.invalidResponse("서버 응답이 올바르지 않습니다.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw OnlineSubtitleError.httpError(http.statusCode, body)
        }

        let decoded = try JSONDecoder().decode(OSSearchResponse.self, from: data)
        return decoded.data.compactMap { entry -> OnlineSubtitleResult? in
            guard let file = entry.attributes.files.first else { return nil }
            return OnlineSubtitleResult(
                id: entry.id,
                fileID: file.file_id,
                fileName: file.file_name ?? entry.attributes.release ?? "subtitle.srt",
                releaseName: entry.attributes.release ?? file.file_name ?? "Unknown Release",
                language: entry.attributes.language ?? "ko",
                downloadCount: entry.attributes.download_count ?? 0,
                rating: entry.attributes.ratings ?? 0.0,
                fps: entry.attributes.fps,
                hearingImpaired: entry.attributes.hearing_impaired ?? false,
                fromTrusted: entry.attributes.from_trusted ?? false,
                movieHashMatch: entry.attributes.moviehash_match ?? false,
                uploader: entry.attributes.uploader?.name ?? "Unknown"
            )
        }
    }

    // MARK: - Optional Login & Download

    private func ensureAuthToken(apiKey: String, username: String, password: String) async -> String? {
        if let cached = cachedAuthToken { return cached }
        guard !username.isEmpty, !password.isEmpty else { return nil }

        guard let url = URL(string: "\(baseURL)/login") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let payload = ["username": username, "password": password]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String else {
            return nil
        }
        cachedAuthToken = token
        return token
    }

    public func downloadSubtitle(
        fileID: Int,
        apiKey: String,
        username: String = "",
        password: String = ""
    ) async throws -> Data {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw OnlineSubtitleError.missingAPIKey
        }

        let token = await ensureAuthToken(apiKey: trimmedKey, username: username, password: password)

        guard let url = URL(string: "\(baseURL)/download") else {
            throw OnlineSubtitleError.invalidResponse("잘못된 다운로드 URL입니다.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(trimmedKey, forHTTPHeaderField: "Api-Key")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let bodyObj: [String: Any] = ["file_id": fileID, "sub_format": "srt"]
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OnlineSubtitleError.invalidResponse("다운로드 링크 요청 실패")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw OnlineSubtitleError.httpError(http.statusCode, body)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let linkStr = json["link"] as? String,
              let downloadURL = URL(string: linkStr) else {
            throw OnlineSubtitleError.downloadFailed("자막 다운로드 링크를 응답에서 찾지 못했습니다.")
        }

        let (fileData, fileResp) = try await session.data(from: downloadURL)
        guard let fileHTTP = fileResp as? HTTPURLResponse, (200..<300).contains(fileHTTP.statusCode) else {
            throw OnlineSubtitleError.downloadFailed("자막 파일 다운로드에 실패했습니다.")
        }
        return fileData
    }
}

// MARK: - OpenSubtitles API DTOs

private struct OSSearchResponse: Decodable {
    let data: [OSEntry]
}

private struct OSEntry: Decodable {
    let id: String
    let attributes: OSAttributes
}

private struct OSAttributes: Decodable {
    let language: String?
    let download_count: Int?
    let ratings: Double?
    let release: String?
    let fps: Double?
    let hearing_impaired: Bool?
    let from_trusted: Bool?
    let moviehash_match: Bool?
    let uploader: OSUploader?
    let files: [OSFile]
}

private struct OSUploader: Decodable {
    let name: String?
}

private struct OSFile: Decodable {
    let file_id: Int
    let file_name: String?
}

import SwiftUI
import BlueRayCore

struct OnlineSubtitleSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var subtitleManager: SubtitleManager

    @State private var query: String = ""
    @State private var yearText: String = ""
    @State private var selectedLanguage: String = "ko"
    @State private var downloadingID: Int?
    @State private var downloadError: String?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Label("인터넷 자막 검색 (OpenSubtitles)", systemImage: "globe")
                    .font(.headline)
                Spacer()
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            // Search Controls
            HStack(spacing: 10) {
                TextField("영화 / 작품 제목 입력 (영문 권장)", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runSearch() }

                TextField("연도", text: $yearText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                    .onSubmit { runSearch() }

                Picker("언어", selection: $selectedLanguage) {
                    Text("한국어 (ko)").tag("ko")
                    Text("영어 (en)").tag("en")
                }
                .frame(width: 120)

                Button("검색") { runSearch() }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .disabled(subtitleManager.isSearchingOnline)
            }
            .padding(16)

            if settings.openSubtitlesAPIKey.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("OpenSubtitles.com 무료 API 키가 필요합니다. 환경설정(⌘,) > 온라인 자막에서 입력해 주세요.")
                        .font(.caption)
                    Spacer()
                }
                .padding(10)
                .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 16)
            }

            if let err = subtitleManager.onlineSearchError ?? downloadError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }

            // Results List
            if subtitleManager.isSearchingOnline {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView("OpenSubtitles 검색 중...")
                    Spacer()
                }
            } else if subtitleManager.onlineResults.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "text.magnifyingglass")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("검색 결과가 없습니다.")
                        .foregroundStyle(.secondary)
                    Text("영문 원제목으로 검색하면 더 정확합니다. 한글 자막이 없다면 영문 자막을 찾아 AI 번역할 수도 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    Spacer()
                }
            } else {
                List(subtitleManager.onlineResults) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.releaseName)
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                if item.movieHashMatch {
                                    Text("해시 일치")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.green.opacity(0.25), in: Capsule())
                                        .foregroundStyle(.green)
                                }
                                if item.fromTrusted {
                                    Text("신뢰")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.blue.opacity(0.25), in: Capsule())
                                        .foregroundStyle(.cyan)
                                }
                            }

                            HStack(spacing: 12) {
                                Label("\(item.downloadCount)", systemImage: "arrow.down.circle")
                                if item.rating > 0 {
                                    Label(String(format: "%.1f", item.rating), systemImage: "star.fill")
                                }
                                if let fps = item.fps, fps > 0 {
                                    Text(String(format: "%.3f fps", fps))
                                }
                                Text("업로더: \(item.uploader)")
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if downloadingID == item.fileID {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button("적용") {
                                downloadAndApply(item)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(width: 640, height: 480)
        .onAppear {
            let parsed = subtitleManager.defaultOnlineSearchQuery()
            query = parsed.query
            if let y = parsed.year {
                yearText = String(y)
            }
            if subtitleManager.onlineResults.isEmpty && !settings.openSubtitlesAPIKey.isEmpty {
                runSearch()
            }
        }
    }

    private func runSearch() {
        downloadError = nil
        let year = Int(yearText.trimmingCharacters(in: .whitespaces))
        Task {
            await subtitleManager.searchOnlineSubtitles(
                query: query,
                year: year,
                language: selectedLanguage
            )
        }
    }

    private func downloadAndApply(_ item: OnlineSubtitleResult) {
        downloadingID = item.fileID
        downloadError = nil
        Task {
            do {
                try await subtitleManager.downloadAndApplyOnlineSubtitle(item)
                downloadingID = nil
                dismiss()
            } catch {
                downloadingID = nil
                downloadError = error.localizedDescription
            }
        }
    }
}

import SwiftUI
import BlueRayCore

/// Native macOS Blu-ray Disc Menu: lets users browse all Titles / Episodes / Chapters
/// on a Blu-ray disc, BDMV folder, or ISO image instead of always playing the whole disc.
struct BlurayDiscMenuSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var engine: PlaybackEngine

    let discPath: String

    @State private var summary: BlurayDiscSummary?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var hideShortClips: Bool = true
    @State private var expandedTitleIndex: Int?

    private var displayedTitles: [BlurayTitleSummary] {
        guard let summary else { return [] }
        let filtered = hideShortClips
            ? summary.titles.filter { $0.duration >= 60.0 || $0.index == summary.mainTitleIndex }
            : summary.titles
        return filtered.isEmpty ? summary.titles : filtered
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: "opticaldisc.fill")
                    .font(.title2)
                    .foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary?.effectiveName ?? URL(fileURLWithPath: discPath).lastPathComponent)
                        .font(.headline)
                    Text("블루레이 디스크 메뉴 · 타이틀 및 에피소드 선택")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    engine.openBlurayMenu(path: discPath)
                    dismiss()
                } label: {
                    Label("블루레이 원본 메뉴로 시작", systemImage: "tv.and.mediabox")
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)

                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            // Preferred Audio Language Bar
            HStack(spacing: 12) {
                Label("시작 음성 언어:", systemImage: "speaker.wave.2.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.cyan)
                Picker("시작 음성 언어", selection: $settings.preferredAudioLanguage) {
                    Text("디스크 기본값").tag("auto")
                    Text("일본어 (JPN)").tag("jpn")
                    Text("한국어 (KOR)").tag("kor")
                    Text("영어 (ENG)").tag("eng")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)

                Spacer()
                Toggle("1분 미만 숨기기", isOn: $hideShortClips)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)

            Divider()

            if isLoading {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView("블루레이 타이틀 목록 불러오는 중...")
                    Spacer()
                }
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    Spacer()
                }
            } else if let summary {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        // Info banner
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.cyan)
                            Text("원하는 에피소드나 타이틀을 선택해 재생하세요. 각 항목을 클릭하면 챕터별 바로 이동도 가능합니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("총 \(displayedTitles.count)개 표시 (전체 \(summary.titles.count)개)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)

                        ForEach(displayedTitles) { title in
                            titleCard(title: title, summary: summary)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(width: 680, height: 520)
        .onAppear {
            loadDiscSummary()
        }
    }

    @ViewBuilder
    private func titleCard(title: BlurayTitleSummary, summary: BlurayDiscSummary) -> some View {
        let isPlayingThis = engine.discSummary?.path == summary.path &&
            engine.currentTitleSummary?.index == title.index &&
            engine.state.isActive
        let isMain = title.index == summary.mainTitleIndex
        let isExpanded = expandedTitleIndex == title.index

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        expandedTitleIndex = isExpanded ? nil : title.index
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.bold())
                        .frame(width: 18, height: 18)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(titleDisplayName(title: title, isMain: isMain))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white)

                        if isPlayingThis {
                            badge("재생 중", color: .green)
                        }
                        if isMain {
                            badge(title.duration > 5400 ? "전체 재생 (메인)" : "메인 타이틀", color: .cyan)
                        }
                    }

                    HStack(spacing: 12) {
                        Label(title.formattedDuration, systemImage: "clock")
                        Label("챕터 \(title.chapterCount)개", systemImage: "bookmark")
                        if !title.audioLanguages.isEmpty {
                            let audLangs = Set(title.audioLanguages.map { $0.uppercased() }).sorted().joined(separator: ", ")
                            Label("음성 \(title.audioStreamCount) (\(audLangs))", systemImage: "speaker.wave.2")
                        } else if !title.primaryAudioLanguage.isEmpty {
                            Label("음성 \(title.audioStreamCount) (\(title.primaryAudioLanguage.uppercased()))", systemImage: "speaker.wave.2")
                        }
                        if title.pgStreamCount > 0 {
                            let langs = Set(title.subtitleLanguages.map { $0.uppercased() }).sorted().joined(separator: ", ")
                            Label("자막 \(title.pgStreamCount) (\(langs))", systemImage: "captions.bubble")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button(isPlayingThis ? "처음부터" : "재생") {
                    engine.openBluray(
                        path: summary.path,
                        titleIndex: title.index,
                        preferredAudioLanguage: settings.preferredAudioLanguage
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(isPlayingThis ? .green : .cyan)
                .controlSize(.small)
            }

            // Expandable Chapter List
            if isExpanded && !title.chapters.isEmpty {
                Divider().overlay(.white.opacity(0.08))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 8)], spacing: 8) {
                    ForEach(title.chapters) { chapter in
                        Button {
                            if isPlayingThis {
                                engine.jumpToChapter(chapter)
                            } else {
                                engine.openBluray(path: summary.path, titleIndex: title.index, startTime: chapter.startTime)
                            }
                            dismiss()
                        } label: {
                            HStack {
                                Text(chapter.title)
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(MediaTimeFormatter.format(chapter.startTime))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 26)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isPlayingThis ? Color.cyan.opacity(0.14) : Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(isPlayingThis ? Color.cyan.opacity(0.5) : Color.white.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private func titleDisplayName(title: BlurayTitleSummary, isMain: Bool) -> String {
        let base = "타이틀 \(title.index + 1) (Playlist \(String(format: "%05d", title.playlist)))"
        if title.duration >= 1100 && title.duration <= 3600 {
            return "에피소드 · \(base)"
        }
        return base
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.24), in: Capsule())
            .foregroundStyle(color)
    }

    private func loadDiscSummary() {
        let normalized = DiscDetector.normalizedBlurayRootPath(discPath)
        if let existing = engine.discSummary, existing.path == normalized {
            self.summary = existing
            self.expandedTitleIndex = engine.currentTitleSummary?.index
            return
        }

        isLoading = true
        errorMessage = nil
        let keyfile = settings.resolvedAACSKeyFilePath

        Task.detached(priority: .userInitiated) {
            do {
                let inspected = try MediaBridge.inspectBlurayDisc(path: normalized, keyfilePath: keyfile)
                await MainActor.run {
                    self.summary = inspected
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }
}

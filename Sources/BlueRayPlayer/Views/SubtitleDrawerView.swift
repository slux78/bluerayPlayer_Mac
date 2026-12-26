import SwiftUI
import AppKit
import BlueRayCore

struct SubtitleDrawerView: View {
    @EnvironmentObject var coordinator: PlayerCoordinator
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var engine: PlaybackEngine
    @EnvironmentObject var subtitleManager: SubtitleManager

    private var activeAudioStream: MediaStreamInfo? {
        engine.audioStreams.first(where: { $0.streamIndex == engine.activeAudioStreamIndex })
            ?? engine.audioStreams.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Drawer Header
            HStack {
                Label("자막 · AI 번역", systemImage: "captions.bubble.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        coordinator.isSubtitleDrawerOpen = false
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
            }
            .padding(16)

            Divider().overlay(.white.opacity(0.12))

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. Smart Actions (Online Search + Pre-Translation + Real-Time)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("스마트 한글 자막")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.cyan)

                        Button {
                            coordinator.isOnlineSearchSheetPresented = true
                        } label: {
                            HStack {
                                Image(systemName: "globe")
                                Text("인터넷에서 한글 자막 찾기")
                                Spacer()
                                if !subtitleManager.onlineResults.isEmpty {
                                    Text("\(subtitleManager.onlineResults.count)건")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.cyan.opacity(0.25), in: Capsule())
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                            }
                            .padding(10)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)

                        // Audio-Direct Whisper STT -> Korean Subtitle Generator (avoids JP->EN->KO double translation!)
                        if let audio = activeAudioStream {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "waveform.badge.mic")
                                        .foregroundStyle(.teal)
                                    Text("원본 음성에서 직접 한글 자막 생성")
                                        .font(.callout.weight(.semibold))
                                }
                                Text("선택한 음성을 추출 → Whisper 로컬 음성인식 → 한국어 직번역(.srt 영구 저장). 영문 중역 없이 자연스럽습니다.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)

                                if engine.audioStreams.count > 1 {
                                    Picker("음성 트랙", selection: Binding(
                                        get: { audio.streamIndex },
                                        set: { engine.selectAudioStream($0) }
                                    )) {
                                        ForEach(engine.audioStreams) { st in
                                            Text(st.displayLabel).tag(st.streamIndex)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .font(.caption)
                                }

                                Button {
                                    subtitleManager.startAudioToKoreanSubtitleGeneration(
                                        audioStreamIndex: audio.streamIndex,
                                        audioLanguage: audio.language
                                    )
                                } label: {
                                    Label(
                                        "\(audio.languageDisplayName) 음성으로 한글 자막 만들기",
                                        systemImage: "waveform"
                                    )
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.teal)
                                .controlSize(.regular)
                                .disabled(subtitleManager.preTranslationProgress.isRunning)
                            }
                            .padding(12)
                            .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        }

                        // Pre-translate entire English track (Text or PGS OCR)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("영문 자막 사전 일괄 번역")
                                        .font(.callout.weight(.semibold))
                                    Text("PGS 이미지 OCR + 문맥 반영 자연스러운 번역 · 캐시 저장")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }

                            if subtitleManager.preTranslationProgress.isRunning {
                                VStack(alignment: .leading, spacing: 6) {
                                    ProgressView(value: subtitleManager.preTranslationProgress.fraction)
                                        .tint(.cyan)
                                    HStack {
                                        Text(subtitleManager.preTranslationProgress.statusMessage)
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.85))
                                        Spacer()
                                        Button("취소") {
                                            subtitleManager.cancelPreTranslation()
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                            } else {
                                Button {
                                    subtitleManager.startPreTranslation()
                                } label: {
                                    Label(
                                        "\(settings.translationProvider.shortName)로 전체 사전 번역 시작",
                                        systemImage: "wand.and.stars"
                                    )
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.cyan)
                                .controlSize(.regular)
                                .disabled(subtitleManager.availableTracks.isEmpty)
                            }

                            if case .failed(let err) = subtitleManager.preTranslationProgress.phase {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            } else if subtitleManager.preTranslationProgress.phase == .completed {
                                Text(subtitleManager.preTranslationProgress.statusMessage)
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }
                        .padding(12)
                        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))

                        // Real-time Translation Toggle
                        Toggle(isOn: $subtitleManager.isLiveTranslationEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("실시간 자막 번역 (\(settings.translationProvider.shortName))")
                                    .font(.callout.weight(.medium))
                                Text("재생하면서 영문 자막을 한글로 번역하고 자동 저장 (이미 저장된 대사는 재번역 없이 즉시 표시)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        .padding(10)
                        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

                        if let banner = subtitleManager.statusBanner, !banner.isEmpty {
                            Text(banner)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        }

                        // Persistent Saved Subtitle Cache Card
                        if subtitleManager.savedTranslatedCueCount > 0 {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Image(systemName: "externaldrive.badge.checkmark")
                                        .foregroundStyle(.green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("자동 저장된 한글 자막: \(subtitleManager.savedTranslatedCueCount)줄")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text(subtitleManager.isCacheComplete
                                             ? "전체 저장 완료 · 다음 재생 시 실시간 번역 없이 즉시 출력"
                                             : "실시간 번역 누적 저장 중 · 저장된 구간은 즉시 출력")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                HStack(spacing: 8) {
                                    if let fileURL = subtitleManager.savedSubtitleFileURL {
                                        Button {
                                            subtitleManager.flushLiveCacheNow()
                                            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                                        } label: {
                                            Label("자막 파일 보기", systemImage: "folder")
                                                .font(.caption2)
                                                .frame(maxWidth: .infinity)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }

                                    Button(role: .destructive) {
                                        subtitleManager.clearSavedTranslationCache()
                                    } label: {
                                        Label("캐시 초기화", systemImage: "trash")
                                            .font(.caption2)
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(10)
                            .background(.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    Divider().overlay(.white.opacity(0.1))

                    // 2. Subtitle Tracks List
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("자막 트랙")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.cyan)
                            Spacer()
                            Button {
                                coordinator.openExternalSubtitlePanel()
                            } label: {
                                Label("파일 추가", systemImage: "plus")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }

                        // Off option
                        trackRow(
                            title: "자막 끄기",
                            badge: nil,
                            isSelected: !subtitleManager.isSubtitlesVisible || subtitleManager.selectedTrackID == nil
                        ) {
                            subtitleManager.disableSubtitles()
                        }

                        ForEach(subtitleManager.availableTracks) { track in
                            trackRow(
                                title: track.title,
                                badge: track.isKorean ? "한글" : (track.isBitmapEmbedded ? "PGS" : track.language.uppercased()),
                                isSelected: subtitleManager.isSubtitlesVisible && subtitleManager.selectedTrackID == track.id
                            ) {
                                subtitleManager.selectTrack(track)
                            }
                        }
                    }

                    Divider().overlay(.white.opacity(0.1))

                    // 3. Display Mode & Timing Offset
                    VStack(alignment: .leading, spacing: 12) {
                        Text("표시 및 싱크 설정")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.cyan)

                        Picker("표시 방식", selection: $settings.subtitleDisplayMode) {
                            ForEach(SubtitleDisplayMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("글자 크기")
                                    .font(.caption)
                                Spacer()
                                Text("\(Int(settings.subtitleFontSize))pt")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $settings.subtitleFontSize, in: 18...56, step: 1)
                                .tint(.cyan)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("자막 싱크 보정")
                                    .font(.caption)
                                Spacer()
                                let off = settings.subtitleOffsetSeconds
                                let dirText = abs(off) < 0.05 ? "" : (off > 0 ? " (늦게)" : " (빨리)")
                                Text(String(format: "%+.1f초%@", off, dirText))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(abs(off) >= 0.05 ? .orange : .cyan)
                            }
                            Text("자막이 빨리 나오면 + (늦게), 늦게 나오면 - (빨리)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 4) {
                                ForEach([-1.0, -0.5, -0.1, 0.0, 0.1, 0.5, 1.0], id: \.self) { delta in
                                    Button(delta == 0 ? "0초" : String(format: "%+.1f", delta)) {
                                        if delta == 0 {
                                            settings.subtitleOffsetSeconds = 0
                                        } else {
                                            settings.subtitleOffsetSeconds = (settings.subtitleOffsetSeconds + delta).rounded(toPlaces: 1)
                                        }
                                        subtitleManager.refreshActiveSubtitle()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }

                        if !subtitleManager.cues.isEmpty {
                            HStack(spacing: 8) {
                                Button {
                                    coordinator.exportTranslatedSubtitlePanel(bilingual: false)
                                } label: {
                                    Label("한글 .srt 저장", systemImage: "square.and.arrow.down")
                                        .font(.caption)
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button {
                                    coordinator.exportTranslatedSubtitlePanel(bilingual: true)
                                } label: {
                                    Label("한영 .srt 저장", systemImage: "text.alignleft")
                                        .font(.caption)
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 340)
        .background(.ultraThinMaterial)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(.white.opacity(0.12))
                .frame(width: 1)
        }
    }

    private func trackRow(
        title: String,
        badge: String?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? .cyan : .secondary)
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer()
                if let badge {
                    Text(badge)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            badge == "한글" ? Color.green.opacity(0.28) : Color.white.opacity(0.12),
                            in: Capsule()
                        )
                        .foregroundStyle(badge == "한글" ? .green : .white.opacity(0.8))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.cyan.opacity(0.16) : Color.white.opacity(0.04))
            )
        }
        .buttonStyle(.plain)
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}

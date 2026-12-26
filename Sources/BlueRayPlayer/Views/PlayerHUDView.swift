import SwiftUI
import AppKit
import BlueRayCore

struct PlayerHUDView: View {
    @EnvironmentObject var coordinator: PlayerCoordinator
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var engine: PlaybackEngine
    @EnvironmentObject var subtitleManager: SubtitleManager

    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            if engine.isInteractiveMenuVisible {
                HStack(spacing: 8) {
                    Image(systemName: "cursorarrow.click.2")
                        .foregroundStyle(.cyan)
                    Text("블루레이 원본 메뉴 활성 중 · 마우스 클릭 또는 방향키(↑↓←→) + Enter로 메뉴를 선택하세요")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.88))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 14)
                .allowsHitTesting(false)
            } else {
                bottomBar
            }
        }
        .background(
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 110)
                Spacer()
                if !engine.isInteractiveMenuVisible {
                    LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 160)
                }
            }
            .allowsHitTesting(false)
        )
    }

    // MARK: - Top Control Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                engine.stopPlayback(keepIdle: true)
                subtitleManager.reset()
                coordinator.isSubtitleDrawerOpen = false
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .help("홈으로 돌아가기")

            VStack(alignment: .leading, spacing: 2) {
                Text(engine.mediaTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    if engine.videoSize.width > 0 {
                        Text("\(Int(engine.videoSize.width))×\(Int(engine.videoSize.height)) · \(String(format: "%.2f", engine.fps))fps")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.68))
                    }
                    if let banner = subtitleManager.statusBanner {
                        Text("· \(banner)")
                            .font(.caption2)
                            .foregroundStyle(.cyan.opacity(0.95))
                            .lineLimit(1)
                    }
                    if abs(settings.subtitleOffsetSeconds) >= 0.05 {
                        Button {
                            settings.subtitleOffsetSeconds = 0
                            subtitleManager.refreshActiveSubtitle()
                        } label: {
                            Text(String(format: "싱크 %+.1f초 ✕", settings.subtitleOffsetSeconds))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("자막 싱크 보정 초기화 (0초)")
                    }
                }
            }

            Spacer()

            // Blu-ray On-Disc Top Menu & Popup Menu + Title List
            if let disc = engine.discSummary {
                Button {
                    engine.openTopMenu()
                } label: {
                    Label("원본 메뉴", systemImage: "tv.and.mediabox")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("블루레이 디스크 원본 탑 메뉴 열기 (⌘M)")

                if engine.isMenuMode && engine.isPopupMenuAvailable {
                    Button {
                        engine.togglePopupMenu()
                    } label: {
                        Label("팝업", systemImage: "menubar.rectangle")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("블루레이 팝업 메뉴 열기/닫기 (⌘P)")
                }

                Button {
                    coordinator.openDiscMenu(path: disc.path)
                } label: {
                    Label("타이틀", systemImage: "list.bullet.rectangle")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("에피소드·타이틀·오디오 직접 선택 (⌘E)")
            }

            // Blu-ray Chapter Selector
            if let chapters = engine.currentTitleSummary?.chapters, !chapters.isEmpty {
                Menu {
                    ForEach(chapters) { ch in
                        Button("\(ch.title) (\(MediaTimeFormatter.format(ch.startTime)))") {
                            engine.jumpToChapter(ch)
                        }
                    }
                } label: {
                    Label("챕터", systemImage: "bookmark")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            // Audio Track Selector
            if !engine.audioStreams.isEmpty {
                Menu {
                    ForEach(engine.audioStreams) { stream in
                        Button {
                            engine.selectAudioStream(stream.streamIndex)
                        } label: {
                            let active = stream.streamIndex == engine.activeAudioStreamIndex
                            Text("\(active ? "✓ " : "")\(stream.displayLabel)")
                        }
                    }
                } label: {
                    Label("오디오", systemImage: "speaker.wave.2")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            // Subtitle & Translation Drawer Toggle
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    coordinator.isSubtitleDrawerOpen.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "captions.bubble.fill")
                    Text("자막 · 번역")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(coordinator.isSubtitleDrawerOpen ? .black : .white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    coordinator.isSubtitleDrawerOpen
                        ? AnyShapeStyle(Color.cyan)
                        : AnyShapeStyle(.ultraThinMaterial),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help("자막 및 AI 번역 패널 열기 (⌘S)")

            SettingsLink {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 13))
                    .frame(width: 30, height: 30)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .help("환경설정 (⌘,)")
        }
        .padding(.horizontal, 20)
        .padding(.top, 34)
        .padding(.bottom, 10)
    }

    // MARK: - Bottom Cinema Controls

    private var bottomBar: some View {
        VStack(spacing: 10) {
            // Live Pre-Translation Progress Bar (when running)
            if subtitleManager.preTranslationProgress.isRunning {
                HStack(spacing: 10) {
                    ProgressView(value: subtitleManager.preTranslationProgress.fraction)
                        .progressViewStyle(.linear)
                        .tint(.cyan)
                        .frame(maxWidth: 220)
                    Text(subtitleManager.preTranslationProgress.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                    Button("취소") {
                        subtitleManager.cancelPreTranslation()
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
            }

            // Timeline Scrubber with Chapter Marks
            VStack(spacing: 4) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Slider(
                            value: Binding(
                                get: { isScrubbing ? scrubTime : engine.currentTime },
                                set: { newVal in
                                    scrubTime = newVal
                                    if !isScrubbing {
                                        engine.seek(to: newVal)
                                    }
                                }
                            ),
                            in: 0...max(1, engine.duration),
                            onEditingChanged: { editing in
                                isScrubbing = editing
                                if !editing {
                                    engine.seek(to: scrubTime)
                                }
                            }
                        )
                        .tint(.cyan)

                        // Chapter tick indicators
                        if let chapters = engine.currentTitleSummary?.chapters, engine.duration > 0 {
                            ForEach(chapters) { ch in
                                let ratio = ch.startTime / engine.duration
                                if ratio > 0.01 && ratio < 0.99 {
                                    Rectangle()
                                        .fill(Color.white.opacity(0.75))
                                        .frame(width: 2, height: 8)
                                        .position(x: geo.size.width * ratio, y: geo.size.height / 2)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                    }
                }
                .frame(height: 22)

                HStack {
                    Text(MediaTimeFormatter.format(isScrubbing ? scrubTime : engine.currentTime))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer()
                    Text("-\(MediaTimeFormatter.format(max(0, engine.duration - (isScrubbing ? scrubTime : engine.currentTime))))")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
            }

            // Main Transport Controls
            HStack(spacing: 18) {
                // Volume
                HStack(spacing: 8) {
                    Button {
                        engine.isMuted.toggle()
                    } label: {
                        Image(systemName: engine.isMuted || engine.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 14))
                            .frame(width: 22)
                    }
                    .buttonStyle(.plain)

                    Slider(value: $engine.volume, in: 0...1)
                        .frame(width: 84)
                        .tint(.white)
                }

                Spacer()

                // Transport buttons
                HStack(spacing: 20) {
                    Button { engine.previousChapter() } label: {
                        Image(systemName: "backward.end.fill").font(.system(size: 16))
                    }
                    .buttonStyle(.plain)
                    .help("이전 챕터 (⌘[)")

                    Button { engine.seekRelative(-10) } label: {
                        Image(systemName: "gobackward.10").font(.system(size: 18))
                    }
                    .buttonStyle(.plain)
                    .help("10초 뒤로 (←)")

                    Button { engine.togglePlayPause() } label: {
                        Image(systemName: engine.state == .playing ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help("재생/일시정지 (Space)")

                    Button { engine.seekRelative(10) } label: {
                        Image(systemName: "goforward.10").font(.system(size: 18))
                    }
                    .buttonStyle(.plain)
                    .help("10초 앞으로 (→)")

                    Button { engine.nextChapter() } label: {
                        Image(systemName: "forward.end.fill").font(.system(size: 16))
                    }
                    .buttonStyle(.plain)
                    .help("다음 챕터 (⌘])")
                }

                Spacer()

                // Right Quick Actions: Speed, Live Translate, Fullscreen
                HStack(spacing: 12) {
                    Menu {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                            Button("\(String(format: "%.2gx", rate))") {
                                engine.playbackRate = rate
                            }
                        }
                    } label: {
                        Text(String(format: "%.2gx", engine.playbackRate))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    Button {
                        subtitleManager.isLiveTranslationEnabled.toggle()
                    } label: {
                        Label("실시간 번역", systemImage: "sparkles")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(subtitleManager.isLiveTranslationEnabled ? .black : .white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                subtitleManager.isLiveTranslationEnabled ? Color.cyan : Color.white.opacity(0.14),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .help("영문 자막 실시간 한글 번역 토글")

                    Button {
                        NSApp.keyWindow?.toggleFullScreen(nil)
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("전체 화면 전환")
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                )
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 18)
    }
}

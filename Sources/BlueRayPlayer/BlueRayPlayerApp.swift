import SwiftUI
import AppKit
import BlueRayCore

@MainActor
final class PlayerCoordinator: ObservableObject {
    let settings: AppSettings
    let engine: PlaybackEngine
    let subtitleManager: SubtitleManager

    @Published var isSubtitleDrawerOpen: Bool = false
    @Published var isOnlineSearchSheetPresented: Bool = false
    @Published var discMenuTargetPath: String? = nil

    func openDiscMenu(path: String? = nil) {
        if let path {
            discMenuTargetPath = path
        } else if let current = engine.discSummary?.path {
            discMenuTargetPath = current
        } else if let firstDisc = engine.detectedDiscs.first?.path {
            discMenuTargetPath = firstDisc
        }
    }

    init() {
        let settings = AppSettings.shared
        self.settings = settings
        self.engine = PlaybackEngine(settings: settings)
        self.subtitleManager = SubtitleManager(settings: settings)

        bind()

        // Check and update the latest available LLM model catalog automatically on app launch
        Task {
            await settings.refreshAvailableModels()
        }
    }

    private func bind() {
        engine.onMediaLoaded = { [weak self] source, title, subStreams, _ in
            self?.subtitleManager.configureForMedia(
                source: source,
                title: title,
                embeddedStreams: subStreams
            )
        }
        engine.onPlaybackTimeUpdated = { [weak self] time in
            self?.subtitleManager.updatePlaybackTime(time)
        }
        engine.onEmbeddedSubtitleText = { [weak self] text, start, end in
            self?.subtitleManager.handleEmbeddedSubtitleText(text, startTime: start, endTime: end)
        }
        engine.onEmbeddedSubtitleBitmap = { [weak self] overlay, clear, pts in
            self?.subtitleManager.handleEmbeddedSubtitleBitmap(overlay, clear: clear, pts: pts)
        }
        subtitleManager.onSelectEmbeddedStream = { [weak self] streamIndex in
            self?.engine.selectEmbeddedSubtitleStream(streamIndex)
        }
    }

    func openFilePanel(directoriesOnly: Bool = false, isoOnly: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directoriesOnly
        panel.canChooseDirectories = directoriesOnly || !isoOnly
        panel.allowsMultipleSelection = false
        if directoriesOnly {
            panel.message = "블루레이 디스크 볼륨 또는 BDMV 폴더를 선택하세요."
        } else if isoOnly {
            panel.message = "블루레이 ISO 이미지 파일을 선택하세요."
            panel.allowedContentTypes = [.init(filenameExtension: "iso")].compactMap { $0 }
        } else {
            panel.message = "동영상 파일(MKV, M2TS, MP4, ISO) 또는 블루레이 폴더를 선택하세요."
        }
        if panel.runModal() == .OK, let url = panel.url {
            if DiscDetector.isBlurayPath(url.path) {
                discMenuTargetPath = DiscDetector.normalizedBlurayRootPath(url.path)
            } else {
                engine.openURL(url)
            }
        }
    }

    func openExternalSubtitlePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "외부 자막 파일(.srt, .ass, .vtt, .smi)을 선택하세요."
        if panel.runModal() == .OK, let url = panel.url {
            subtitleManager.loadExternalSubtitleFile(url: url)
        }
    }

    func exportTranslatedSubtitlePanel(bilingual: Bool = false) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(engine.mediaTitle.isEmpty ? "subtitle" : engine.mediaTitle).ko.srt"
        panel.message = "번역된 한글 자막(.srt)을 저장할 위치를 선택하세요."
        if panel.runModal() == .OK, let url = panel.url {
            try? subtitleManager.exportCurrentSubtitlesToSRT(url: url, bilingual: bilingual)
        }
    }
}

@main
struct BlueRayPlayerApp: App {
    @StateObject private var coordinator = PlayerCoordinator()

    init() {
        // Ensure app activates cleanly when launched from terminal or bundle
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("BlueRay Player") {
            ContentView()
                .environmentObject(coordinator)
                .environmentObject(coordinator.settings)
                .environmentObject(coordinator.engine)
                .environmentObject(coordinator.subtitleManager)
                .preferredColorScheme(.dark)
                .frame(minWidth: 960, minHeight: 600)
                .onAppear {
                    NSApp.activate(ignoringOtherApps: true)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    coordinator.engine.saveCurrentProgressNow()
                    coordinator.subtitleManager.flushLiveCacheNow()
                    coordinator.subtitleManager.cancelPreTranslation()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("동영상 / ISO / 폴더 열기...") {
                    coordinator.openFilePanel()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("블루레이 디스크 / BDMV 폴더 열기...") {
                    coordinator.openFilePanel(directoriesOnly: true)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Divider()

                Button("외부 자막 파일 불러오기 (.srt/.ass/.smi)...") {
                    coordinator.openExternalSubtitlePanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(!coordinator.engine.state.isActive)

                Button("번역 자막 .srt 내보내기...") {
                    coordinator.exportTranslatedSubtitlePanel()
                }
                .disabled(coordinator.subtitleManager.cues.isEmpty)
            }

            CommandMenu("재생") {
                Button(coordinator.engine.state == .playing ? "일시정지" : "재생") {
                    coordinator.engine.togglePlayPause()
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!coordinator.engine.state.isActive)

                Button("10초 뒤로") {
                    coordinator.engine.seekRelative(-10)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(!coordinator.engine.state.isActive)

                Button("10초 앞으로") {
                    coordinator.engine.seekRelative(10)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(!coordinator.engine.state.isActive)

                Divider()

                Button("블루레이 원본 탑 메뉴 열기") {
                    coordinator.engine.openTopMenu()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(coordinator.engine.discSummary == nil)

                Button("블루레이 팝업 메뉴 토글") {
                    coordinator.engine.togglePopupMenu()
                }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(!coordinator.engine.isMenuMode)

                Button("블루레이 타이틀 · 에피소드 목록") {
                    coordinator.openDiscMenu()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(coordinator.engine.discSummary == nil && coordinator.engine.detectedDiscs.isEmpty)

                Button("이전 챕터") {
                    coordinator.engine.previousChapter()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!coordinator.engine.state.isActive)

                Button("다음 챕터") {
                    coordinator.engine.nextChapter()
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!coordinator.engine.state.isActive)

                Divider()

                Button("음소거 토글") {
                    coordinator.engine.isMuted.toggle()
                }
                .keyboardShortcut("m", modifiers: .command)
            }

            CommandMenu("자막 · 번역") {
                Button("자막 패널 열기/닫기") {
                    coordinator.isSubtitleDrawerOpen.toggle()
                }
                .keyboardShortcut("s", modifiers: .command)

                Button("인터넷에서 한글 자막 검색...") {
                    coordinator.isOnlineSearchSheetPresented = true
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!coordinator.engine.state.isActive)

                Button("영문 자막 사전 일괄 번역 시작") {
                    coordinator.subtitleManager.startPreTranslation()
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(!coordinator.engine.state.isActive)

                Divider()

                Toggle("실시간 번역 활성화", isOn: Binding(
                    get: { coordinator.subtitleManager.isLiveTranslationEnabled },
                    set: { coordinator.subtitleManager.isLiveTranslationEnabled = $0 }
                ))
                    .disabled(!coordinator.engine.state.isActive)

                Toggle("자막 표시", isOn: Binding(
                    get: { coordinator.subtitleManager.isSubtitlesVisible },
                    set: { coordinator.subtitleManager.isSubtitlesVisible = $0 }
                ))
            }
        }

        Settings {
            SettingsView()
                .environmentObject(coordinator.settings)
                .preferredColorScheme(.dark)
        }
    }
}

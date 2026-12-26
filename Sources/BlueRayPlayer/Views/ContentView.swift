import SwiftUI
import UniformTypeIdentifiers
import BlueRayCore

struct ContentView: View {
    @EnvironmentObject var coordinator: PlayerCoordinator
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var engine: PlaybackEngine
    @EnvironmentObject var subtitleManager: SubtitleManager

    @State private var isHUDVisible: Bool = true
    @State private var hideHUDTask: Task<Void, Never>?
    @State private var isDropTargeted: Bool = false

    private let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "smi", "sami"]

    var body: some View {
        ZStack {
            // Invisible macOS 15+ Apple Translation bridge
            AppleTranslationBridgeView()

            switch engine.state {
            case .idle:
                WelcomeView()

            case .loading(let message):
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 16) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.cyan)
                        Text(message)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }

            case .error(let message):
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.orange)
                        Text("재생할 수 없습니다")
                            .font(.title2.bold())
                            .foregroundStyle(.white)
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 480)
                        Button("홈으로 돌아가기") {
                            engine.stopPlayback(keepIdle: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                    }
                    .padding(32)
                }

            case .playing, .paused, .ended:
                playerStage
            }

            // Drag & Drop Highlight Overlay
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.cyan, style: StrokeStyle(lineWidth: 3, dash: [10]))
                    .background(Color.cyan.opacity(0.12))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 46))
                                .foregroundStyle(.cyan)
                            Text(engine.state.isActive
                                 ? "동영상·블루레이 열기 또는 자막(.srt/.ass/.smi) 추가"
                                 : "여기에 놓아 블루레이 / 동영상 재생")
                                .font(.headline)
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(16)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .sheet(isPresented: $coordinator.isOnlineSearchSheetPresented) {
            OnlineSubtitleSheet()
                .environmentObject(settings)
                .environmentObject(subtitleManager)
        }
        .sheet(isPresented: Binding(
            get: { coordinator.discMenuTargetPath != nil },
            set: { if !$0 { coordinator.discMenuTargetPath = nil } }
        )) {
            if let path = coordinator.discMenuTargetPath {
                BlurayDiscMenuSheet(discPath: path)
                    .environmentObject(settings)
                    .environmentObject(engine)
            }
        }
    }

    private var playerStage: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black.ignoresSafeArea()

                VideoCanvasView(engine: engine)
                    .ignoresSafeArea()

                // Real Blu-ray HDMV Interactive Graphics (IG) Menu Overlay
                if let igImage = engine.menuOverlayImage {
                    GeometryReader { geo in
                        let fitted = aspectFittedRect(contentSize: engine.videoSize, in: geo.size)
                        Image(decorative: igImage, scale: 1.0)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: fitted.midX, y: fitted.midY)
                            .allowsHitTesting(false)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }

                let isBottomHUDVisible = (isHUDVisible || engine.state == .paused || engine.state == .ended) && !engine.isInteractiveMenuVisible

                if !engine.isInteractiveMenuVisible {
                    SubtitleOverlayView(
                        subtitleManager: subtitleManager,
                        videoSize: engine.videoSize,
                        isBottomHUDVisible: isBottomHUDVisible
                    )
                }

                if isHUDVisible || engine.state == .paused || engine.state == .ended || engine.isInteractiveMenuVisible {
                    PlayerHUDView()
                        .transition(.opacity)
                }

                // Resume-from-last-position Proposal Banner
                if let prompt = engine.pendingResumePrompt, !engine.isInteractiveMenuVisible {
                    VStack {
                        HStack(spacing: 12) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.cyan)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("이전에 멈춘 위치부터 이어서 볼까요?")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text("마지막 재생 위치: \(prompt.formattedPosition)")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.78))
                            }

                            Spacer(minLength: 8)

                            Button {
                                engine.acceptResumePrompt()
                            } label: {
                                Label("이어보기", systemImage: "play.fill")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                            .controlSize(.small)

                            Button("처음부터") {
                                engine.dismissResumePrompt()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(.ultraThinMaterial)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Color.cyan.opacity(0.35), lineWidth: 1)
                                )
                        )
                        .shadow(color: .black.opacity(0.45), radius: 12, x: 0, y: 6)
                        .frame(maxWidth: 480)
                        .padding(.top, 82)
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.22), value: engine.pendingResumePrompt?.id)
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    revealHUDTemporarily()
                case .ended:
                    break
                }
            }
            .onTapGesture {
                revealHUDTemporarily()
            }

            if coordinator.isSubtitleDrawerOpen {
                SubtitleDrawerView()
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isHUDVisible)
        .animation(.easeInOut(duration: 0.2), value: coordinator.isSubtitleDrawerOpen)
    }

    private func revealHUDTemporarily() {
        isHUDVisible = true
        hideHUDTask?.cancel()
        hideHUDTask = Task {
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if engine.state == .playing && !coordinator.isSubtitleDrawerOpen {
                    isHUDVisible = false
                }
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else {
                return
            }
            Task { @MainActor in
                let ext = url.pathExtension.lowercased()
                if subtitleExtensions.contains(ext) && engine.state.isActive {
                    subtitleManager.loadExternalSubtitleFile(url: url)
                } else {
                    engine.openURL(url)
                }
            }
        }
        return true
    }

    private func aspectFittedRect(contentSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard contentSize.width > 0, contentSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let scale = min(containerSize.width / contentSize.width, containerSize.height / contentSize.height)
        let w = contentSize.width * scale
        let h = contentSize.height * scale
        return CGRect(
            x: (containerSize.width - w) / 2,
            y: (containerSize.height - h) / 2,
            width: w,
            height: h
        )
    }
}

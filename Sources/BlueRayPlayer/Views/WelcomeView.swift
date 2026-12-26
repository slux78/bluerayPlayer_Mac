import SwiftUI
import AppKit
import BlueRayCore

struct WelcomeView: View {
    @EnvironmentObject var coordinator: PlayerCoordinator
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var engine: PlaybackEngine
    @State private var showAACSGuide = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.08, blue: 0.13),
                    Color(red: 0.03, green: 0.04, blue: 0.07)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 28) {
                    // Header
                    VStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [Color.cyan.opacity(0.35), Color.blue.opacity(0.08)],
                                        center: .center,
                                        startRadius: 8,
                                        endRadius: 52
                                    )
                                )
                                .frame(width: 84, height: 84)
                            Image(systemName: "opticaldisc.fill")
                                .font(.system(size: 42))
                                .foregroundStyle(
                                    LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing)
                                )
                        }

                        Text("BlueRay Player")
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)

                        Text("macOS 네이티브 블루레이 플레이어 · PGS OCR · AI 자연스러운 한글 자막 번역")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.68))
                    }
                    .padding(.top, 26)

                    // Detected Physical Blu-ray Discs
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("연결된 블루레이 디스크", systemImage: "opticaldisc")
                                .font(.headline)
                                .foregroundStyle(.white.opacity(0.9))
                            Spacer()
                            Button {
                                engine.refreshDetectedDiscs()
                            } label: {
                                Label("새로고침", systemImage: "arrow.clockwise")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if engine.detectedDiscs.isEmpty {
                            HStack(spacing: 12) {
                                Image(systemName: "eject")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                Text("마운트된 블루레이 디스크가 없습니다. 외장 블루레이 드라이브에 디스크를 넣거나 아래에서 BDMV 폴더 / ISO / 리핑 파일을 열어주세요.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                        } else {
                            ForEach(engine.detectedDiscs) { disc in
                                HStack {
                                    Image(systemName: "opticaldisc.fill")
                                        .font(.title2)
                                        .foregroundStyle(.cyan)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(disc.volumeName)
                                            .font(.headline)
                                            .foregroundStyle(.white)
                                        Text(disc.path)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    HStack(spacing: 8) {
                                        if let recent = settings.recentItems.first(where: { $0.path == disc.path && $0.lastPosition >= 15.0 }) {
                                            Button {
                                                engine.openBluray(
                                                    path: disc.path,
                                                    titleIndex: recent.lastTitleIndex,
                                                    startTime: recent.lastPosition
                                                )
                                            } label: {
                                                Label("이어보기 (\(MediaTimeFormatter.format(recent.lastPosition)))", systemImage: "clock.arrow.circlepath")
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .tint(.teal)
                                        }

                                        Button {
                                            engine.openBlurayMenu(path: disc.path)
                                        } label: {
                                            Label("블루레이 원본 메뉴", systemImage: "tv.and.mediabox")
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.cyan)

                                        Button {
                                            coordinator.openDiscMenu(path: disc.path)
                                        } label: {
                                            Label("타이틀 선택", systemImage: "list.bullet.rectangle")
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                                .padding(14)
                                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }

                    // Action Cards
                    HStack(spacing: 16) {
                        actionCard(
                            icon: "folder.fill",
                            title: "BDMV 폴더 / 디스크",
                            subtitle: "블루레이 폴더 직접 재생",
                            accent: .cyan
                        ) {
                            coordinator.openFilePanel(directoriesOnly: true)
                        }

                        actionCard(
                            icon: "doc.zipper",
                            title: "블루레이 ISO 이미지",
                            subtitle: "마운트 없이 .iso 바로 재생",
                            accent: .indigo
                        ) {
                            coordinator.openFilePanel(isoOnly: true)
                        }

                        actionCard(
                            icon: "film.fill",
                            title: "동영상 파일 열기",
                            subtitle: "MKV · M2TS · MP4 · MOV",
                            accent: .teal
                        ) {
                            coordinator.openFilePanel()
                        }
                    }

                    // Drag & Drop Hint
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.doc")
                            .foregroundStyle(.cyan.opacity(0.85))
                        Text("팁: 블루레이 폴더, .iso, .mkv, .m2ts 파일을 이 창에 바로 드래그 앤 드롭해도 재생됩니다.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 14)
                    .background(.white.opacity(0.04), in: Capsule())

                    // Recent History
                    if !settings.recentItems.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("최근 재생 항목", systemImage: "clock")
                                    .font(.headline)
                                    .foregroundStyle(.white.opacity(0.9))
                                Spacer()
                                Button("기록 지우기") {
                                    settings.clearRecents()
                                }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }

                            VStack(spacing: 6) {
                                ForEach(settings.recentItems.prefix(6)) { item in
                                    Button {
                                        if item.isBluray {
                                            engine.openBluray(path: item.path, titleIndex: item.lastTitleIndex)
                                        } else {
                                            engine.openFile(path: item.path)
                                        }
                                    } label: {
                                        HStack {
                                            Image(systemName: item.isBluray ? "opticaldisc" : "film")
                                                .foregroundStyle(item.isBluray ? .cyan : .teal)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(item.title)
                                                    .font(.callout.weight(.medium))
                                                    .foregroundStyle(.white)
                                                    .lineLimit(1)
                                                Text(item.path)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            if item.lastPosition >= 15.0 {
                                                Text("이어보기 · \(MediaTimeFormatter.format(item.lastPosition))")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.cyan)
                                                    .padding(.horizontal, 8)
                                                    .padding(.vertical, 3)
                                                    .background(Color.cyan.opacity(0.16), in: Capsule())
                                            }
                                            Image(systemName: "play.circle.fill")
                                                .foregroundStyle(.white.opacity(0.65))
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // Status Footer (Translation / OpenSubtitles / AACS)
                    HStack(spacing: 12) {
                        statusPill(
                            icon: "sparkles",
                            title: "번역 엔진: \(settings.translationProvider.shortName)",
                            ok: settings.hasConfiguredLLMKey
                        )
                        statusPill(
                            icon: "globe",
                            title: settings.openSubtitlesAPIKey.isEmpty ? "OpenSubtitles 미설정" : "OpenSubtitles 연결됨",
                            ok: !settings.openSubtitlesAPIKey.isEmpty
                        )
                        Button {
                            showAACSGuide.toggle()
                        } label: {
                            statusPill(
                                icon: "key.fill",
                                title: settings.hasAACSKeyFile ? "AACS KEYDB 준비됨" : "AACS 키 설정 안내",
                                ok: settings.hasAACSKeyFile
                            )
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showAACSGuide) {
                            aacsGuidePopover
                        }

                        Spacer()

                        SettingsLink {
                            Label("설정 (⌘,)", systemImage: "gearshape")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
                .frame(maxWidth: 780)
                .padding(.horizontal, 32)
            }
        }
    }

    private func actionCard(
        icon: String,
        title: String,
        subtitle: String,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 26))
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.62))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.white.opacity(0.1), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func statusPill(icon: String, title: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Image(systemName: icon)
                .font(.caption2)
            Text(title)
                .font(.caption)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.white.opacity(0.07), in: Capsule())
    }

    private var aacsGuidePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("상용 블루레이 AACS 복호화 안내")
                .font(.headline)
            Text("암호화되지 않은 BDMV/MKV/M2TS 파일은 별도 설정 없이 바로 재생됩니다. 시판 암호화 블루레이 디스크를 재생하려면 libaacs용 `KEYDB.cfg` 파일을 아래 경로에 배치해야 합니다:")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("~/.config/aacs/KEYDB.cfg")
                .font(.system(.caption, design: .monospaced))
                .padding(6)
                .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))

            Button("~/.config/aacs 폴더 생성 및 열기") {
                let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/aacs")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                NSWorkspace.shared.open(dir)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 340)
    }
}

import SwiftUI
import AppKit
import BlueRayCore

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings

    @State private var isTestingTranslation = false
    @State private var testTranslationResult: String?
    @State private var testTranslationError: String?

    var body: some View {
        TabView {
            translationTab
                .tabItem {
                    Label("번역 엔진", systemImage: "sparkles")
                }

            onlineSubtitlesTab
                .tabItem {
                    Label("온라인 자막", systemImage: "globe")
                }

            blurayAndAppearanceTab
                .tabItem {
                    Label("블루레이 · 재생", systemImage: "opticaldisc")
                }
        }
        .frame(width: 600, height: 480)
        .padding(8)
    }

    // MARK: - Translation Tab

    private var translationTab: some View {
        Form {
            Section("번역 엔진 및 자동화 모드") {
                Picker("번역 엔진", selection: $settings.translationProvider) {
                    ForEach(TranslationProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }

                Picker("한글 자막 없을 때 동작", selection: $settings.autoTranslationMode) {
                    ForEach(AutoTranslationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            if settings.translationProvider == .gemini {
                Section("Gemini API 설정") {
                    SecureField("Gemini API Key (AQ....)", text: $settings.geminiAPIKey)
                    if settings.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Label("API 키가 비어 있습니다. 키를 입력하지 않으면 Gemini 대신 Apple 온디바이스 번역이 실행됩니다.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Picker("모델 선택", selection: Binding(
                            get: {
                                settings.cachedGeminiModels.contains(where: { $0.id == settings.geminiModel })
                                    ? settings.geminiModel
                                    : "__custom__"
                            },
                            set: { newVal in
                                if newVal != "__custom__" {
                                    settings.geminiModel = newVal
                                }
                            }
                        )) {
                            ForEach(settings.cachedGeminiModels) { model in
                                Text(model.pickerLabel).tag(model.id)
                            }
                            Divider()
                            Text("직접 입력").tag("__custom__")
                        }

                        Button {
                            Task {
                                await settings.refreshAvailableModels()
                            }
                        } label: {
                            if settings.isRefreshingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(settings.isRefreshingModels)
                        .help("Google API에서 최신 모델 목록 즉시 불러오기")
                    }
                    TextField("모델 ID (직접 입력 시)", text: $settings.geminiModel)
                        .font(.system(.callout, design: .monospaced))
                    HStack(spacing: 6) {
                        if let status = settings.modelSyncStatusMessage {
                            Text(status)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("앱 시작 시 최신 Gemini 모델 목록을 자동으로 확인·업데이트합니다.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if let syncDate = settings.lastModelCatalogSyncDate {
                            Spacer()
                            Text("업데이트: \(syncDate.formatted(date: .omitted, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            } else if settings.translationProvider == .openAI {
                Section("OpenAI / 호환 LLM API 설정 (Ollama·LM Studio 지원)") {
                    SecureField("API Key (로컬 LLM은 비워두어도 됨)", text: $settings.openAIAPIKey)
                    TextField("Base URL", text: $settings.openAIBaseURL)
                    HStack {
                        Picker("모델 선택", selection: Binding(
                            get: {
                                settings.cachedOpenAIModels.contains(where: { $0.id == settings.openAIModel })
                                    ? settings.openAIModel
                                    : "__custom__"
                            },
                            set: { newVal in
                                if newVal != "__custom__" {
                                    settings.openAIModel = newVal
                                }
                            }
                        )) {
                            ForEach(settings.cachedOpenAIModels) { model in
                                Text(model.pickerLabel).tag(model.id)
                            }
                            Divider()
                            Text("직접 입력").tag("__custom__")
                        }

                        Button {
                            Task {
                                await settings.refreshAvailableModels()
                            }
                        } label: {
                            if settings.isRefreshingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(settings.isRefreshingModels)
                        .help("최신 모델 목록 즉시 불러오기")
                    }
                    TextField("모델명 (직접 입력 시)", text: $settings.openAIModel)
                        .font(.system(.callout, design: .monospaced))
                    if let status = settings.modelSyncStatusMessage {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Section("Apple 온디바이스 번역") {
                    Text("macOS 15+ 내장 Apple Translation 프레임워크를 사용해 API 키 없이 무료·오프라인으로 번역합니다. 최초 실행 시 macOS가 영어/한국어 언어팩 다운로드를 요청할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if settings.translationProvider != .appleOnDevice {
                Section("영화 자막 번역 스타일 프롬프트") {
                    TextEditor(text: $settings.customTranslationStylePrompt)
                        .font(.system(size: 12))
                        .frame(height: 88)
                    HStack {
                        Spacer()
                        Button("기본 프롬프트 복원") {
                            settings.customTranslationStylePrompt = AppSettings.defaultTranslationPrompt
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("연결 테스트") {
                HStack {
                    Button {
                        runTranslationTest()
                    } label: {
                        if isTestingTranslation {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("테스트 번역 실행")
                        }
                    }
                    .disabled(isTestingTranslation)

                    if let res = testTranslationResult {
                        Text("결과: \"\(res)\"")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else if let err = testTranslationError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Online Subtitles Tab

    private var onlineSubtitlesTab: some View {
        Form {
            Section("OpenSubtitles.com REST API") {
                SecureField("OpenSubtitles API Key", text: $settings.openSubtitlesAPIKey)
                TextField("사용자 이름 (선택 · 일일 다운로드 한도 증가)", text: $settings.openSubtitlesUsername)
                SecureField("비밀번호 (선택)", text: $settings.openSubtitlesPassword)
                Toggle("한글 자막이 없을 때 자동으로 인터넷 검색 알림", isOn: $settings.autoSearchOnlineSubtitles)
            }

            Section("API 키 발급 안내") {
                Text("OpenSubtitles.com 계정을 만든 뒤 Consumers 페이지에서 무료 API 키를 발급받을 수 있습니다. 영화 파일 해시(OSDbHash)와 블루레이 제목을 기반으로 정확한 싱크의 한글 자막을 검색합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Link("OpenSubtitles API Consumers 페이지 열기", destination: URL(string: "https://www.opensubtitles.com/en/consumers")!)
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Blu-ray & Appearance Tab

    private var blurayAndAppearanceTab: some View {
        Form {
            Section("비디오 디코딩") {
                Toggle("Apple VideoToolbox 하드웨어 가속 디코딩 (권장)", isOn: $settings.enableHardwareDecode)
                Text("H.264 / HEVC(4K) / MPEG-2를 Apple Silicon 미디어 엔진으로 가속하고, VC-1 등 미지원 코덱은 자동으로 소프트웨어 디코딩으로 전환됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("블루레이 AACS 복호화 (KEYDB.cfg)") {
                HStack {
                    Image(systemName: settings.hasAACSKeyFile ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(settings.hasAACSKeyFile ? .green : .orange)
                    Text(settings.hasAACSKeyFile ? "KEYDB.cfg 감지됨" : "KEYDB.cfg 파일 없음")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Button("폴더 열기") {
                        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/aacs")
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(dir)
                    }
                    .controlSize(.small)
                }

                TextField("KEYDB.cfg 경로", text: $settings.aacsKeyFilePath)
                    .font(.system(.caption, design: .monospaced))
            }

            Section("자막 스타일") {
                Picker("기본 표시 모드", selection: $settings.subtitleDisplayMode) {
                    ForEach(SubtitleDisplayMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                HStack {
                    Text("글자 크기 (\(Int(settings.subtitleFontSize))pt)")
                    Slider(value: $settings.subtitleFontSize, in: 18...56, step: 1)
                }

                HStack {
                    Text("하단 여백 (\(Int(settings.subtitleBottomMargin))pt)")
                    Slider(value: $settings.subtitleBottomMargin, in: 16...140, step: 2)
                }

                HStack {
                    Text("자막 배경 투명도 (\(Int(settings.subtitleBackgroundOpacity * 100))%)")
                    Slider(value: $settings.subtitleBackgroundOpacity, in: 0...0.9, step: 0.05)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func runTranslationTest() {
        isTestingTranslation = true
        testTranslationResult = nil
        testTranslationError = nil

        let config = TranslationConfig(from: settings)
        let service = TranslationService()

        Task {
            do {
                let output = try await service.testConnection(config: config)
                await MainActor.run {
                    isTestingTranslation = false
                    testTranslationResult = output
                }
            } catch {
                await MainActor.run {
                    isTestingTranslation = false
                    testTranslationError = error.localizedDescription
                }
            }
        }
    }
}

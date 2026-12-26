import SwiftUI
import Translation
import BlueRayCore

/// Invisible SwiftUI bridge hosting persistent macOS 15+ Apple native `TranslationSession`s
/// for BOTH English→Korean (`en→ko`) AND Japanese→Korean (`ja→ko`) direct on-device translation.
struct AppleTranslationBridgeView: View {
    @ObservedObject var bridge: AppleTranslationBridge = .shared

    var body: some View {
        ZStack {
            SingleLanguageTranslationHost(bridge: bridge, sourceLanguage: "en")
            SingleLanguageTranslationHost(bridge: bridge, sourceLanguage: "ja")
        }
        .allowsHitTesting(false)
    }
}

private struct SingleLanguageTranslationHost: View {
    @ObservedObject var bridge: AppleTranslationBridge
    let sourceLanguage: String
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onAppear {
                ensureConfiguration()
            }
            .onChange(of: bridge.needsActivationTick) { _, _ in
                ensureConfiguration()
            }
            .translationTask(configuration) { session in
                var prepared = false
                await MainActor.run {
                    bridge.isSessionReady = true
                }

                while !Task.isCancelled {
                    guard let request = await bridge.nextRequest(for: sourceLanguage) else {
                        break
                    }
                    do {
                        if !prepared {
                            try await session.prepareTranslation()
                            prepared = true
                        }
                        let requests = request.texts.enumerated().map { idx, txt in
                            TranslationSession.Request(sourceText: txt, clientIdentifier: "\(idx)")
                        }
                        let responses = try await session.translations(from: requests)
                        var ordered = request.texts
                        for resp in responses {
                            if let idStr = resp.clientIdentifier, let idx = Int(idStr), idx < ordered.count {
                                ordered[idx] = resp.targetText
                            }
                        }
                        await MainActor.run {
                            request.resolve(with: .success(ordered))
                        }
                    } catch {
                        prepared = false
                        await MainActor.run {
                            request.resolve(with: .failure(error))
                        }
                    }
                }
            }
    }

    private func ensureConfiguration() {
        if configuration == nil {
            configuration = TranslationSession.Configuration(
                source: Locale.Language(identifier: sourceLanguage),
                target: Locale.Language(identifier: "ko")
            )
        }
    }
}

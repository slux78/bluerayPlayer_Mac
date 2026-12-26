import SwiftUI
import BlueRayCore

/// Renders native Korean / bilingual text subtitles (bottom-center) or Blu-ray PGS bitmap overlays.
struct SubtitleOverlayView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject var subtitleManager: SubtitleManager
    let videoSize: CGSize
    var isBottomHUDVisible: Bool = false

    private var effectiveBottomMargin: CGFloat {
        guard isBottomHUDVisible else {
            return settings.subtitleBottomMargin
        }
        let hudClearance: CGFloat = subtitleManager.preTranslationProgress.isRunning ? 202 : 162
        return max(settings.subtitleBottomMargin, hudClearance)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                // 1. PGS Bitmap Subtitle Overlay (when displaying native PGS graphics)
                if let bmp = subtitleManager.activePresentation.bitmapOverlay,
                   subtitleManager.activePresentation.koreanText == nil {
                    let fitted = aspectFittedRect(contentSize: videoSize, in: geo.size)
                    let scaleX = fitted.width / max(1, bmp.canvasSize.width)
                    let scaleY = fitted.height / max(1, bmp.canvasSize.height)
                    let drawW = bmp.rect.width * scaleX
                    let drawH = bmp.rect.height * scaleY
                    let drawX = fitted.minX + (bmp.rect.minX + bmp.rect.width / 2) * scaleX
                    let rawDrawY = fitted.minY + (bmp.rect.minY + bmp.rect.height / 2) * scaleY
                    let maxCenterY = geo.size.height - effectiveBottomMargin - drawH / 2
                    let drawY = isBottomHUDVisible ? min(rawDrawY, maxCenterY) : rawDrawY

                    Image(decorative: bmp.image, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: drawW, height: drawH)
                        .position(x: drawX, y: drawY)
                        .allowsHitTesting(false)
                }

                // 2. Styled Korean / Bilingual Text Subtitle Overlay (centered at bottom)
                VStack(alignment: .center, spacing: 8) {
                    Spacer(minLength: 0)

                    if subtitleManager.activePresentation.isTranslatingLive {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                            Text("한국어 번역 중...")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                    }

                    if let ko = subtitleManager.activePresentation.koreanText, !ko.isEmpty {
                        subtitleTextBlock(
                            primary: ko,
                            secondary: subtitleManager.activePresentation.originalText
                        )
                    } else if let orig = subtitleManager.activePresentation.originalText, !orig.isEmpty {
                        subtitleTextBlock(primary: orig, secondary: nil)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.horizontal, 48)
                .padding(.bottom, effectiveBottomMargin)
                .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.easeInOut(duration: 0.2), value: effectiveBottomMargin)
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func subtitleTextBlock(primary: String, secondary: String?) -> some View {
        VStack(alignment: .center, spacing: 6) {
            Text(primary)
                .font(.system(size: settings.subtitleFontSize, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.95), radius: 3, x: 0, y: 2)
                .shadow(color: .black.opacity(0.8), radius: 1, x: 0, y: 0)

            if let secondary, !secondary.isEmpty, secondary != primary {
                Text(secondary)
                    .font(.system(size: max(14, settings.subtitleFontSize * 0.62), weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.82))
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.9), radius: 2, x: 0, y: 1)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(settings.subtitleBackgroundOpacity))
        )
        .frame(maxWidth: .infinity, alignment: .center)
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

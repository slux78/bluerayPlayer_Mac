import Foundation
import CoreGraphics
import Vision

/// Native macOS OCR engine powered by Apple Vision (`VNRecognizeTextRequest`)
/// specifically tuned for Blu-ray PGS bitmap subtitles.
public final class PGSOCREngine: Sendable {
    public init() {}

    /// Recognizes text from a Blu-ray PGS bitmap `CGImage`.
    public func recognizeText(
        from image: CGImage,
        languages: [String] = ["en-US"],
        fastMode: Bool = false
    ) async -> String? {
        let prepared = preprocessForOCR(image) ?? image

        return await Task.detached(priority: fastMode ? .userInitiated : .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = fastMode ? .fast : .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = languages
            request.minimumTextHeight = 0.03

            let handler = VNImageRequestHandler(cgImage: prepared, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return nil
            }

            guard let observations = request.results, !observations.isEmpty else {
                return nil
            }

            // Sort top-to-bottom (Vision origin is bottom-left, so higher minY/midY comes first)
            let sorted = observations.sorted { lhs, rhs in
                let yDiff = abs(lhs.boundingBox.midY - rhs.boundingBox.midY)
                if yDiff > 0.08 {
                    return lhs.boundingBox.midY > rhs.boundingBox.midY
                }
                return lhs.boundingBox.minX < rhs.boundingBox.minX
            }

            var lines: [String] = []
            for obs in sorted {
                guard let candidate = obs.topCandidates(1).first,
                      candidate.confidence >= 0.25 else { continue }
                let cleaned = Self.cleanOCRText(candidate.string)
                if !cleaned.isEmpty {
                    lines.append(cleaned)
                }
            }

            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }.value
    }

    /// Composites transparent PGS white/outlined subtitle bitmaps onto a padded dark canvas
    /// (upscaling small bitmaps slightly) so Apple Vision achieves near-100% accuracy.
    public func preprocessForOCR(_ image: CGImage) -> CGImage? {
        let pad = 28
        let scale: Int = (image.height < 70) ? 2 : 1
        let targetW = image.width * scale + pad * 2
        let targetH = image.height * scale + pad * 2
        guard targetW > 0, targetH > 0 else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Solid dark background makes white/yellow PGS movie subtitles pop cleanly
        ctx.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.04, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))

        ctx.interpolationQuality = .high
        ctx.draw(
            image,
            in: CGRect(x: pad, y: pad, width: image.width * scale, height: image.height * scale)
        )
        return ctx.makeImage()
    }

    public static func cleanOCRText(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Common PGS OCR confusion: vertical bar for capital I at word starts
        s = s.replacingOccurrences(of: #"(?<=^|\s)\|(?!\w*\|)"#, with: "I", options: .regularExpression)
        s = s.replacingOccurrences(of: "|'", with: "I'")
        s = s.replacingOccurrences(of: "  ", with: " ")
        return s
    }
}

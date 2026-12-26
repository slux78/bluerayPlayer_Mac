import SwiftUI
import AppKit
import AVFoundation
import BlueRayCore

/// High-performance native macOS video surface backed by `AVSampleBufferDisplayLayer`,
/// with full mouse & keyboard forwarding for real on-disc Blu-ray HDMV interactive menus.
struct VideoCanvasView: NSViewRepresentable {
    @ObservedObject var engine: PlaybackEngine

    func makeNSView(context: Context) -> DisplayLayerHostView {
        let view = DisplayLayerHostView()
        view.engine = engine
        engine.displayLayer = view.displayLayer
        return view
    }

    func updateNSView(_ nsView: DisplayLayerHostView, context: Context) {
        nsView.engine = engine
        if engine.displayLayer !== nsView.displayLayer {
            engine.displayLayer = nsView.displayLayer
        }
        nsView.videoSize = engine.videoSize
        nsView.isInteractiveMenu = engine.isInteractiveMenuVisible
        nsView.isHoveringMenuButton = engine.isHoveringMenuButton
        if engine.isInteractiveMenuVisible && nsView.window?.firstResponder !== nsView {
            nsView.window?.makeFirstResponder(nsView)
        }
    }
}

final class DisplayLayerHostView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    weak var engine: PlaybackEngine?
    var videoSize: CGSize = CGSize(width: 1920, height: 1080)
    var isInteractiveMenu: Bool = false
    var isHoveringMenuButton: Bool = false {
        didSet {
            if isInteractiveMenu && isHoveringMenuButton {
                NSCursor.pointingHand.set()
            } else if oldValue && !isHoveringMenuButton {
                NSCursor.arrow.set()
            }
        }
    }

    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        displayLayer.frame = bounds
        layer?.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isInteractiveMenu, let engine else {
            super.mouseMoved(with: event)
            return
        }
        if let pt = mapPointToBlurayCoordinates(event.locationInWindow) {
            Task { @MainActor in
                engine.handleMenuMouseMove(x: pt.x, y: pt.y)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if isInteractiveMenu, let engine, let pt = mapPointToBlurayCoordinates(event.locationInWindow) {
            Task { @MainActor in
                engine.handleMenuMouseClick(x: pt.x, y: pt.y)
            }
            return
        }
        if event.clickCount == 2 {
            window?.toggleFullScreen(nil)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isInteractiveMenu, let engine else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 126: // Up Arrow
            Task { @MainActor in engine.sendMenuKey(.up) }
        case 125: // Down Arrow
            Task { @MainActor in engine.sendMenuKey(.down) }
        case 123: // Left Arrow
            Task { @MainActor in engine.sendMenuKey(.left) }
        case 124: // Right Arrow
            Task { @MainActor in engine.sendMenuKey(.right) }
        case 36, 76: // Return / Enter
            Task { @MainActor in engine.sendMenuKey(.enter) }
        default:
            super.keyDown(with: event)
        }
    }

    /// Maps an NSView window point (bottom-left origin) into Blu-ray IG plane coordinates (top-left origin, e.g. 1920x1080).
    private func mapPointToBlurayCoordinates(_ windowPoint: NSPoint) -> (x: Int, y: Int)? {
        let local = convert(windowPoint, from: nil)
        guard bounds.width > 0, bounds.height > 0, videoSize.width > 0, videoSize.height > 0 else {
            return nil
        }

        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let drawW = videoSize.width * scale
        let drawH = videoSize.height * scale
        let minX = (bounds.width - drawW) / 2.0
        let minY = (bounds.height - drawH) / 2.0

        let relX = (local.x - minX) / drawW
        // Flip Y: NSView has origin at bottom-left, Blu-ray IG has origin at top-left
        let relY = 1.0 - ((local.y - minY) / drawH)

        guard relX >= 0, relX <= 1, relY >= 0, relY <= 1 else {
            return nil
        }
        let targetW = max(1, videoSize.width)
        let targetH = max(1, videoSize.height)
        return (Int((relX * targetW).rounded()), Int((relY * targetH).rounded()))
    }
}

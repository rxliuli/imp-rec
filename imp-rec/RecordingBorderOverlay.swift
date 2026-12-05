import AppKit
import CoreGraphics
import Foundation

/// Non-interactive dashed border frame shown around a static capture region (`.region` or
/// clicked-window `.window`) while recording.
///
/// Drawn just outside the captured region (`outset = 2 pt`, folding inward only on physical
/// screen edges), fully click-through (`ignoresMouseEvents = true`), hidden during Mission Control
/// (`.transient`), anchored to the active Space, and excluded from capture via `sharingType = .none`
/// plus ScreenCaptureKit application exclusion.
@MainActor
final class RecordingBorderOverlay {
    struct Geometry: Equatable {
        let panelFrame: CGRect
        let localStrokeRect: CGRect
    }

    private var panel: NSPanel?
    private var activeDisplayID: CGDirectDisplayID?
    private var activeGeometry: Geometry?

    static func computeGeometry(
        cgGlobalRect: CGRect,
        screenFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) -> Geometry {
        let appKitRect = CaptureGeometry.cgToAppKit(
            cgGlobalRect, primaryScreenHeight: primaryScreenHeight)
        let outset: CGFloat = 2.0
        let desiredStroke = appKitRect.insetBy(dx: -outset, dy: -outset)

        let safeScreen = screenFrame.insetBy(dx: 1.5, dy: 1.5)
        let minX = max(safeScreen.minX, desiredStroke.minX)
        let minY = max(safeScreen.minY, desiredStroke.minY)
        let maxX = min(safeScreen.maxX, desiredStroke.maxX)
        let maxY = min(safeScreen.maxY, desiredStroke.maxY)
        let strokeGlobal = CGRect(
            x: minX,
            y: minY,
            width: max(2, maxX - minX),
            height: max(2, maxY - minY)
        )

        let panelFrame = strokeGlobal.insetBy(dx: -4, dy: -4).intersection(screenFrame)
        let localStrokeRect = CGRect(
            x: strokeGlobal.minX - panelFrame.minX,
            y: strokeGlobal.minY - panelFrame.minY,
            width: strokeGlobal.width,
            height: strokeGlobal.height
        )
        return Geometry(panelFrame: panelFrame, localStrokeRect: localStrokeRect)
    }

    /// Resolves the screen containing the largest portion of `cgGlobalRect` and shows the
    /// dashed border around its visible intersection (matching `ScreenRecorder`'s display crop).
    func show(forWindowFrame cgGlobalRect: CGRect) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let primaryScreen = screens.first { $0.frame.origin == .zero } ?? screens[0]
        let primaryHeight = primaryScreen.frame.height

        var bestDisplayID: CGDirectDisplayID?
        var bestVisibleRect: CGRect = .null
        var bestArea: CGFloat = 0

        for screen in screens {
            guard
                let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                    as? CGDirectDisplayID
            else { continue }
            let cgScreenFrame = CaptureGeometry.appKitToCG(
                screen.frame, primaryScreenHeight: primaryHeight)
            let intersection = cgGlobalRect.intersection(cgScreenFrame)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestDisplayID = displayID
                bestVisibleRect = intersection
            }
        }

        guard let displayID = bestDisplayID,
            bestVisibleRect.width >= 2, bestVisibleRect.height >= 2
        else { return }
        show(displayID: displayID, cgGlobalRect: bestVisibleRect)
    }

    func show(displayID: CGDirectDisplayID, cgGlobalRect: CGRect) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            hide()
            return
        }
        let primaryScreen = screens.first { $0.frame.origin == .zero } ?? screens[0]
        let screen =
            screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                    as? CGDirectDisplayID) == displayID
            } ?? primaryScreen

        let geometry = Self.computeGeometry(
            cgGlobalRect: cgGlobalRect,
            screenFrame: screen.frame,
            primaryScreenHeight: primaryScreen.frame.height
        )
        guard !geometry.panelFrame.isNull, geometry.panelFrame.width >= 4,
            geometry.panelFrame.height >= 4
        else {
            hide()
            return
        }

        if panel != nil, activeDisplayID == displayID, activeGeometry == geometry {
            return
        }

        hide()

        let panel = NSPanel(
            contentRect: geometry.panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.sharingType = .none

        let borderView = RecordingBorderView(
            frame: NSRect(origin: .zero, size: geometry.panelFrame.size),
            strokeRect: geometry.localStrokeRect
        )
        panel.contentView = borderView
        panel.orderFrontRegardless()
        self.panel = panel
        self.activeDisplayID = displayID
        self.activeGeometry = geometry
    }

    func hide() {
        guard let panel else { return }
        panel.orderOut(nil)
        panel.close()
        self.panel = nil
        self.activeDisplayID = nil
        self.activeGeometry = nil
    }
}

private final class RecordingBorderView: NSView {
    private let strokeRect: CGRect

    init(frame frameRect: NSRect, strokeRect: CGRect) {
        self.strokeRect = strokeRect
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        let dashLengths: [CGFloat] = [5, 4]

        // Dark outer halo so white dashes stay crisp over both light and dark content.
        ctx.setLineDash(phase: 0, lengths: dashLengths)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(2.5)
        ctx.stroke(strokeRect)

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(strokeRect)
        ctx.restoreGState()
    }
}

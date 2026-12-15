import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Selection outcome produced by ``CaptureSelectionOverlay``.
///
/// Decoupled from recording vs. screenshot consumers so the same overlay can be reused
/// for both screen recording and screenshot tools.
enum CaptureSelection: Sendable, Equatable {
    /// User clicked a hovered window (frame in CoreGraphics top-left global coordinates).
    case window(windowID: CGWindowID, frame: CGRect)
    /// User dragged and confirmed a custom rectangular region (rect in CoreGraphics global coordinates).
    case region(displayID: CGDirectDisplayID, globalRect: CGRect)
    /// User clicked empty desktop to capture an entire display (frame in CoreGraphics global coordinates).
    case display(displayID: CGDirectDisplayID, frame: CGRect)
}

/// Pure coordinate and selection-geometry helpers (kept side-effect free for unit testing).
enum CaptureGeometry {
    enum Handle: Equatable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left, move
    }

    /// Converts a rect in AppKit global coordinates (origin bottom-left of primary screen)
    /// to CoreGraphics global coordinates (origin top-left of primary screen).
    static func appKitToCG(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Converts a rect in CoreGraphics global coordinates (origin top-left of primary screen)
    /// to AppKit global coordinates (origin bottom-left of primary screen).
    static func cgToAppKit(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Returns a normalized positive-size rectangle spanning `a` and `b`.
    static func normalizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    /// Computes even pixel dimensions matching H.264 alignment.
    static func evenPixelDimensions(for rect: CGRect, scale: CGFloat) -> (width: Int, height: Int) {
        let s = max(1, scale)
        let w = max(2, Int((rect.width * s).rounded()) & ~1)
        let h = max(2, Int((rect.height * s).rounded()) & ~1)
        return (w, h)
    }

    /// Hit-tests the 8 resize handles and interior move area of `rect` in local AppKit coordinates
    /// (`y` increasing upward).
    ///
    /// Keeps full `tolerance` outside the rect for easy edge/corner grabbing, while capping the
    /// inward hit band to 25% of the smallest dimension so even a `minSize` (16×16) box retains
    /// a draggable `.move` core at its center.
    static func hitTest(point: CGPoint, in rect: CGRect, tolerance: CGFloat = 8) -> Handle? {
        let innerTol = min(tolerance, min(rect.width, rect.height) * 0.25)
        let outerCornerTol = min(tolerance + 2, min(rect.width, rect.height) * 0.35)

        let corners: [(CGPoint, Handle)] = [
            (CGPoint(x: rect.minX, y: rect.maxY), .topLeft),
            (CGPoint(x: rect.maxX, y: rect.maxY), .topRight),
            (CGPoint(x: rect.minX, y: rect.minY), .bottomLeft),
            (CGPoint(x: rect.maxX, y: rect.minY), .bottomRight),
        ]
        for (c, handle) in corners {
            let cornerTol = rect.contains(point) ? innerTol : outerCornerTol
            if hypot(point.x - c.x, point.y - c.y) <= cornerTol {
                return handle
            }
        }

        let inX = point.x >= rect.minX - tolerance && point.x <= rect.maxX + tolerance
        let inY = point.y >= rect.minY - tolerance && point.y <= rect.maxY + tolerance

        if inX && point.y >= rect.maxY - innerTol && point.y <= rect.maxY + tolerance {
            return .top
        }
        if inX && point.y >= rect.minY - tolerance && point.y <= rect.minY + innerTol {
            return .bottom
        }
        if inY && point.x >= rect.minX - tolerance && point.x <= rect.minX + innerTol {
            return .left
        }
        if inY && point.x >= rect.maxX - innerTol && point.x <= rect.maxX + tolerance {
            return .right
        }

        if rect.contains(point) { return .move }
        return nil
    }

    struct ChromeLayout: Equatable {
        let badgeFrame: CGRect
        let actionBarFrame: CGRect?
    }

    /// Computes non-overlapping, in-bounds frames for the dimension badge and optional action bar.
    static func layoutChrome(
        for rect: CGRect,
        within bounds: CGRect,
        badgeSize: CGSize,
        actionBarSize: CGSize?
    ) -> ChromeLayout {
        let edgePad: CGFloat = 12
        let gap: CGFloat = 10
        let barGap: CGFloat = 6

        var barFrame: CGRect?
        if let barSize = actionBarSize {
            var bx = rect.midX - barSize.width / 2
            bx = min(max(edgePad, bx), bounds.width - barSize.width - edgePad)

            let belowY = rect.minY - barSize.height - gap
            let aboveY = rect.maxY + gap
            let by: CGFloat
            if belowY >= edgePad {
                by = belowY
            } else if aboveY + barSize.height <= bounds.height - edgePad {
                by = aboveY
            } else {
                // Full-height selection: place inside bottom with clearance above the bottom handle
                by = min(max(16, rect.minY + 16), bounds.height - barSize.height - edgePad)
            }
            barFrame = CGRect(
                x: bx.rounded(), y: by.rounded(), width: barSize.width, height: barSize.height)
        }

        let badgeW = badgeSize.width
        let badgeH = badgeSize.height
        let clampedX = min(max(edgePad, rect.minX), bounds.width - badgeW - edgePad)

        func isValid(_ candidate: CGRect) -> Bool {
            guard candidate.minX >= edgePad - 0.5,
                candidate.maxX <= bounds.width - edgePad + 0.5,
                candidate.minY >= edgePad - 0.5,
                candidate.maxY <= bounds.height - edgePad + 0.5
            else { return false }
            if let barFrame, candidate.insetBy(dx: -barGap, dy: -barGap).intersects(barFrame) {
                return false
            }
            return true
        }

        var candidates: [CGRect] = [
            // 1. Natural position: above top-left of selection
            CGRect(x: clampedX, y: rect.maxY + 8, width: badgeW, height: badgeH),
        ]
        // 2. If action bar sits above selection, stack badge neatly right above action bar
        if let barFrame, barFrame.minY >= rect.maxY {
            let stackX = min(max(edgePad, barFrame.minX), bounds.width - badgeW - edgePad)
            candidates.append(
                CGRect(x: stackX, y: barFrame.maxY + barGap, width: badgeW, height: badgeH))
        }
        // 3. Inside top-left of selection (only when box is tall enough to contain badge cleanly)
        if rect.height >= badgeH + 20 {
            candidates.append(
                CGRect(x: clampedX, y: rect.maxY - badgeH - 8, width: badgeW, height: badgeH))
        }
        // 4. Right or left of selection top edge (handles thin top-hugging boxes cleanly)
        let sideY = min(max(edgePad, rect.maxY - badgeH), bounds.height - badgeH - edgePad)
        candidates.append(CGRect(x: rect.maxX + 8, y: sideY, width: badgeW, height: badgeH))
        candidates.append(CGRect(x: rect.minX - badgeW - 8, y: sideY, width: badgeW, height: badgeH))
        // 5. Below selection (or below action bar if present below)
        if let barFrame, barFrame.maxY <= rect.minY {
            let belowBarX = min(max(edgePad, barFrame.minX), bounds.width - badgeW - edgePad)
            candidates.append(
                CGRect(
                    x: belowBarX, y: barFrame.minY - badgeH - barGap, width: badgeW, height: badgeH))
        } else {
            candidates.append(
                CGRect(x: clampedX, y: rect.minY - badgeH - 8, width: badgeW, height: badgeH))
        }

        let chosen =
            candidates.first(where: isValid)
            ?? CGRect(
                x: clampedX,
                y: min(max(edgePad, rect.maxY - badgeH - 8), bounds.height - badgeH - edgePad),
                width: badgeW,
                height: badgeH
            )

        return ChromeLayout(
            badgeFrame: CGRect(
                x: chosen.origin.x.rounded(),
                y: chosen.origin.y.rounded(),
                width: badgeW,
                height: badgeH
            ),
            actionBarFrame: barFrame
        )
    }

    /// Applies a resize or move drag delta (in local AppKit coordinates) clamped to `bounds`.
    static func adjustedRect(
        from original: CGRect,
        handle: Handle,
        delta: CGSize,
        within bounds: CGRect,
        minSize: CGFloat = 16
    ) -> CGRect {
        if handle == .move {
            let nx = min(max(bounds.minX, original.minX + delta.width), bounds.maxX - original.width)
            let ny = min(max(bounds.minY, original.minY + delta.height), bounds.maxY - original.height)
            return CGRect(x: nx, y: ny, width: original.width, height: original.height)
        }

        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch handle {
        case .left, .topLeft, .bottomLeft:
            minX = min(max(bounds.minX, original.minX + delta.width), maxX - minSize)
        case .right, .topRight, .bottomRight:
            maxX = max(min(bounds.maxX, original.maxX + delta.width), minX + minSize)
        default:
            break
        }

        switch handle {
        case .bottom, .bottomLeft, .bottomRight:
            minY = min(max(bounds.minY, original.minY + delta.height), maxY - minSize)
        case .top, .topLeft, .topRight:
            maxY = max(min(bounds.maxY, original.maxY + delta.height), minY + minSize)
        default:
            break
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Returns the exact boundary point to magnify when resizing `rect` with `handle`.
    /// Returns `nil` for `.move` since sliding the whole region does not align an edge.
    static func magnifierFocalPoint(
        for rect: CGRect,
        handle: Handle,
        cursor: CGPoint
    ) -> CGPoint? {
        switch handle {
        case .topLeft:
            return CGPoint(x: rect.minX, y: rect.maxY)
        case .topRight:
            return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottomLeft:
            return CGPoint(x: rect.minX, y: rect.minY)
        case .bottomRight:
            return CGPoint(x: rect.maxX, y: rect.minY)
        case .top:
            return CGPoint(x: min(max(rect.minX, cursor.x), rect.maxX), y: rect.maxY)
        case .bottom:
            return CGPoint(x: min(max(rect.minX, cursor.x), rect.maxX), y: rect.minY)
        case .left:
            return CGPoint(x: rect.minX, y: min(max(rect.minY, cursor.y), rect.maxY))
        case .right:
            return CGPoint(x: rect.maxX, y: min(max(rect.minY, cursor.y), rect.maxY))
        case .move:
            return nil
        }
    }

    /// Places the pixel magnifier near `focalPoint` (preferring bottom-right), flipping across
    /// screen edges and avoiding overlap with `badgeFrame`.
    static func layoutLoupe(
        near focalPoint: CGPoint,
        within bounds: CGRect,
        loupeSize: CGSize,
        badgeFrame: CGRect
    ) -> CGRect {
        let edgePad: CGFloat = 12
        let offset: CGFloat = 20

        let rightX = focalPoint.x + offset
        let leftX = focalPoint.x - loupeSize.width - offset
        let belowY = focalPoint.y - loupeSize.height - offset
        let aboveY = focalPoint.y + offset

        let candidates: [CGRect] = [
            CGRect(x: rightX, y: belowY, width: loupeSize.width, height: loupeSize.height),
            CGRect(x: leftX, y: belowY, width: loupeSize.width, height: loupeSize.height),
            CGRect(x: rightX, y: aboveY, width: loupeSize.width, height: loupeSize.height),
            CGRect(x: leftX, y: aboveY, width: loupeSize.width, height: loupeSize.height),
        ]

        func inBounds(_ r: CGRect) -> Bool {
            r.minX >= edgePad - 0.5 && r.maxX <= bounds.width - edgePad + 0.5
                && r.minY >= edgePad - 0.5 && r.maxY <= bounds.height - edgePad + 0.5
        }

        if let best = candidates.first(where: {
            inBounds($0) && (badgeFrame.isEmpty || !$0.insetBy(dx: -6, dy: -6).intersects(badgeFrame))
        }) {
            return CGRect(
                x: best.origin.x.rounded(), y: best.origin.y.rounded(),
                width: loupeSize.width, height: loupeSize.height)
        }
        if let fallback = candidates.first(where: inBounds) {
            return CGRect(
                x: fallback.origin.x.rounded(), y: fallback.origin.y.rounded(),
                width: loupeSize.width, height: loupeSize.height)
        }
        let cx = min(max(edgePad, rightX), bounds.width - loupeSize.width - edgePad)
        let cy = min(max(edgePad, belowY), bounds.height - loupeSize.height - edgePad)
        return CGRect(x: cx.rounded(), y: cy.rounded(), width: loupeSize.width, height: loupeSize.height)
    }
}

// MARK: - Window Discovery

struct WindowCandidate {
    let windowID: CGWindowID
    let cgFrame: CGRect
    let appKitFrame: CGRect
    let ownerName: String

    /// Capturable application window layers: normal (`0`), floating (`3`), modal panels (`8`),
    /// and utility panels (`19`), while excluding desktop backdrops (`< 0`) and system UI layers
    /// (`>= dockWindow`, such as Dock, Notification Center, Menubar, status bar, and overlays).
    static let capturableLayerRange =
        Int(CGWindowLevelForKey(.normalWindow))..<Int(CGWindowLevelForKey(.dockWindow))

    static func isCapturableLayer(_ layer: Int) -> Bool {
        capturableLayerRange.contains(layer)
    }

    static func visibleWindows(
        excludingPID: pid_t,
        primaryScreenHeight: CGFloat
    ) -> [WindowCandidate] {
        guard
            let list = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]]
        else {
            return []
        }

        return filterWindows(
            from: list,
            excludingPID: excludingPID,
            primaryScreenHeight: primaryScreenHeight
        )
    }

    static func filterWindows(
        from list: [[String: Any]],
        excludingPID: pid_t,
        primaryScreenHeight: CGFloat
    ) -> [WindowCandidate] {
        var result: [WindowCandidate] = []
        result.reserveCapacity(list.count)

        for info in list {
            guard
                let layer = info[kCGWindowLayer as String] as? Int, isCapturableLayer(layer),
                let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != excludingPID,
                let windowNumber = info[kCGWindowNumber as String] as? UInt32,
                let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                cgRect.width >= 40, cgRect.height >= 40
            else {
                continue
            }

            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if ownerName == "Window Server" || ownerName == "Dock" {
                continue
            }

            let appKitRect = CaptureGeometry.cgToAppKit(
                cgRect, primaryScreenHeight: primaryScreenHeight)
            result.append(
                WindowCandidate(
                    windowID: CGWindowID(windowNumber),
                    cgFrame: cgRect,
                    appKitFrame: appKitRect,
                    ownerName: ownerName
                ))
        }
        return result
    }
}

// MARK: - Overlay Controller

/// Full-screen multi-display capture selection overlay.
///
/// Unified interaction:
/// - **Hover + single click** a window → immediately selects that window.
/// - **Hover bare desktop + single click** → immediately selects that display.
/// - **Click + drag** → creates an adjustable custom rectangular region with 8 resize handles,
///   drag-to-move, live pixel dimensions, and `Record` (`Return`) / `Cancel` (`Esc`) controls.
@MainActor
final class CaptureSelectionOverlay {
    private enum State {
        case hoveringWindow(WindowCandidate, displayID: CGDirectDisplayID)
        case hoveringDisplay(displayID: CGDirectDisplayID)
        case pressing(
            displayID: CGDirectDisplayID,
            anchorLocal: CGPoint,
            hoveredWindow: WindowCandidate?,
            fromAdjusting: Bool
        )
        case draggingNew(displayID: CGDirectDisplayID, anchorLocal: CGPoint, currentLocal: CGPoint)
        case adjusting(
            displayID: CGDirectDisplayID,
            localRect: CGRect,
            activeHandle: CaptureGeometry.Handle?,
            dragStartLocal: CGPoint,
            currentLocal: CGPoint,
            originalRect: CGRect
        )
    }

    private struct ScreenEntry {
        let screen: NSScreen
        let displayID: CGDirectDisplayID
        let panel: OverlayPanel
        let view: SelectionOverlayView
    }

    private var entries: [ScreenEntry] = []
    private var windows: [WindowCandidate] = []
    private var displaySnapshots: [CGDirectDisplayID: CGImage] = [:]
    private var snapshotTask: Task<Void, Never>?
    private var primaryScreenHeight: CGFloat = 0
    private var state: State = .hoveringDisplay(displayID: CGMainDisplayID())
    private var keyMonitor: Any?
    private var occlusionObservers: [NSObjectProtocol] = []
    private var activateAppObserver: NSObjectProtocol?
    private var spaceChangeObserver: NSObjectProtocol?
    private var isOccluded = false
    private var pendingResumeWorkItem: DispatchWorkItem?
    private var pendingSettleWorkItem: DispatchWorkItem?
    private var lastWindowRefreshTime: CFTimeInterval = 0
    private var onComplete: ((CaptureSelection?) -> Void)?
    private var isActive = false

    var isPresenting: Bool { isActive }

    func present(onComplete: @escaping (CaptureSelection?) -> Void) {
        if isActive {
            cancel()
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            onComplete(nil)
            return
        }

        self.onComplete = onComplete
        self.isActive = true
        self.isOccluded = false
        pendingResumeWorkItem?.cancel()
        pendingResumeWorkItem = nil
        pendingSettleWorkItem?.cancel()
        pendingSettleWorkItem = nil

        let primaryScreen = screens.first { $0.frame.origin == .zero } ?? screens[0]
        self.primaryScreenHeight = primaryScreen.frame.height
        refreshVisibleWindows()

        var created: [ScreenEntry] = []
        for screen in screens {
            let displayID = Self.displayID(for: screen)
            let panel = OverlayPanel(screen: screen)
            let view = SelectionOverlayView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                screen: screen,
                displayID: displayID
            )
            view.onMouseMoved = { [weak self] localPoint in
                self?.handleMouseMoved(localPoint: localPoint, on: displayID)
            }
            view.onMouseDown = { [weak self] localPoint in
                self?.handleMouseDown(localPoint: localPoint, on: displayID)
            }
            view.onMouseDragged = { [weak self] localPoint in
                self?.handleMouseDragged(localPoint: localPoint, on: displayID)
            }
            view.onMouseUp = { [weak self] localPoint in
                self?.handleMouseUp(localPoint: localPoint, on: displayID)
            }
            view.onRightClick = { [weak self] in
                self?.cancel()
            }
            view.onRecordClicked = { [weak self] in
                self?.confirmAdjustedRegion()
            }
            view.onCancelClicked = { [weak self] in
                self?.cancel()
            }

            panel.contentView = view
            created.append(
                ScreenEntry(screen: screen, displayID: displayID, panel: panel, view: view))
        }
        self.entries = created

        installKeyMonitor()
        NSApp.activate(ignoringOtherApps: true)

        let mouseLocation = NSEvent.mouseLocation
        let activeEntry =
            entries.first { $0.screen.frame.contains(mouseLocation) } ?? entries[0]

        for entry in entries {
            entry.panel.orderFrontRegardless()
        }
        activeEntry.panel.makeKeyAndOrderFront(nil)

        let initialLocal = CGPoint(
            x: mouseLocation.x - activeEntry.screen.frame.minX,
            y: mouseLocation.y - activeEntry.screen.frame.minY
        )
        updateHover(localPoint: initialLocal, on: activeEntry.displayID)
        NSCursor.crosshair.set()
        refreshDisplaySnapshot(for: activeEntry.displayID)
    }

    func cancel() {
        finish(with: nil)
    }

    // MARK: - Event Handling

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isActive else { return event }
            return self.handleKeyDown(event) ? nil : event
        }
        occlusionObservers = entries.map { entry in
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: entry.panel,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleOcclusionChange()
                }
            }
        }
        activateAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let activatedPID =
                (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            Task { @MainActor in
                guard let self, self.isActive,
                    activatedPID != ProcessInfo.processInfo.processIdentifier
                else { return }
                // Wait until Mission Control finishes dismissing if currently occluded;
                // otherwise (e.g. Cmd+Tab / Dock click), refresh windows and reclaim key focus.
                if !self.isOccluded {
                    self.scheduleResume(delay: 0.15)
                }
            }
        }
        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                self.scheduleResume(delay: 0.2, settleDelay: 0.55)
            }
        }
    }

    private func handleOcclusionChange() {
        guard isActive else { return }
        let anyVisible = entries.contains { $0.panel.occlusionState.contains(.visible) }
        if !anyVisible {
            isOccluded = true
            pendingResumeWorkItem?.cancel()
            pendingResumeWorkItem = nil
            pendingSettleWorkItem?.cancel()
            pendingSettleWorkItem = nil
            // Do not leave a half-started click/drag dangling across Mission Control.
            switch state {
            case .pressing(let displayID, _, _, _), .draggingNew(let displayID, _, _):
                state = .hoveringDisplay(displayID: displayID)
            case .adjusting(let displayID, let rect, .some, _, _, _):
                state = .adjusting(
                    displayID: displayID,
                    localRect: rect,
                    activeHandle: nil,
                    dragStartLocal: .zero,
                    currentLocal: .zero,
                    originalRect: rect
                )
            default:
                break
            }
        } else if isOccluded {
            isOccluded = false
            scheduleResume(delay: 0.15, settleDelay: 0.5)
        }
    }

    private func scheduleResume(delay: TimeInterval, settleDelay: TimeInterval? = nil) {
        pendingResumeWorkItem?.cancel()
        pendingSettleWorkItem?.cancel()
        pendingSettleWorkItem = nil

        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.resumeAfterSystemTransition()
            }
        }
        pendingResumeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)

        if let settleDelay {
            let settleItem = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    self?.refreshAfterTransitionSettle()
                }
            }
            pendingSettleWorkItem = settleItem
            DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: settleItem)
        }
    }

    private func refreshVisibleWindows() {
        windows = WindowCandidate.visibleWindows(
            excludingPID: ProcessInfo.processInfo.processIdentifier,
            primaryScreenHeight: primaryScreenHeight
        )
        lastWindowRefreshTime = CFAbsoluteTimeGetCurrent()
    }

    private func resumeAfterSystemTransition() {
        pendingResumeWorkItem = nil
        guard isActive, !isOccluded, !entries.isEmpty else { return }

        refreshVisibleWindows()

        let mouseLocation = NSEvent.mouseLocation
        let activeEntry =
            entries.first { $0.screen.frame.contains(mouseLocation) } ?? entries[0]

        NSApp.activate(ignoringOtherApps: true)
        for entry in entries {
            entry.panel.orderFrontRegardless()
        }
        activeEntry.panel.makeKeyAndOrderFront(nil)

        let localPoint = CGPoint(
            x: mouseLocation.x - activeEntry.screen.frame.minX,
            y: mouseLocation.y - activeEntry.screen.frame.minY
        )

        switch state {
        case .hoveringWindow, .hoveringDisplay:
            updateHover(localPoint: localPoint, on: activeEntry.displayID)
            NSCursor.crosshair.set()
        case .adjusting:
            syncViews()
            handleMouseMoved(localPoint: localPoint, on: activeEntry.displayID)
        default:
            updateHover(localPoint: localPoint, on: activeEntry.displayID)
            NSCursor.crosshair.set()
        }
        refreshDisplaySnapshot(for: activeEntry.displayID)
    }

    private func refreshDisplaySnapshot(for displayID: CGDirectDisplayID) {
        guard isActive, let entry = entry(for: displayID) else { return }
        let scale = max(1, entry.screen.backingScaleFactor)
        let targetWidth = max(2, Int((entry.screen.frame.width * scale).rounded()))
        let targetHeight = max(2, Int((entry.screen.frame.height * scale).rounded()))
        let selfPID = ProcessInfo.processInfo.processIdentifier

        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: true)
                guard !Task.isCancelled else { return }
                guard
                    let scDisplay = content.displays.first(where: { $0.displayID == displayID })
                        ?? content.displays.first
                else { return }

                let filter: SCContentFilter
                if let selfApp = content.applications.first(where: { $0.processID == selfPID }) {
                    filter = SCContentFilter(
                        display: scDisplay,
                        excludingApplications: [selfApp],
                        exceptingWindows: []
                    )
                } else {
                    let excludedSelf = content.windows.filter {
                        $0.owningApplication?.processID == selfPID
                    }
                    filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSelf)
                }

                let config = SCStreamConfiguration()
                config.width = targetWidth
                config.height = targetHeight
                config.showsCursor = false

                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: filter, configuration: config)
                guard !Task.isCancelled else { return }

                await MainActor.run { [weak self] in
                    guard let self, self.isActive else { return }
                    self.displaySnapshots[displayID] = image
                    if let targetEntry = self.entry(for: displayID) {
                        targetEntry.view.snapshotImage = image
                        targetEntry.view.needsDisplay = true
                    }
                }
            } catch {
                // Magnifier gracefully falls back to coordinate readout if snapshot fails.
            }
        }
    }

    private func refreshAfterTransitionSettle() {
        pendingSettleWorkItem = nil
        guard isActive, !isOccluded, !entries.isEmpty else { return }

        refreshVisibleWindows()
        let mouseLocation = NSEvent.mouseLocation
        let activeEntry =
            entries.first { $0.screen.frame.contains(mouseLocation) } ?? entries[0]
        let localPoint = CGPoint(
            x: mouseLocation.x - activeEntry.screen.frame.minX,
            y: mouseLocation.y - activeEntry.screen.frame.minY
        )
        switch state {
        case .hoveringWindow, .hoveringDisplay:
            updateHover(localPoint: localPoint, on: activeEntry.displayID)
        default:
            break
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: // Escape
            cancel()
            return true
        case 36, 76, 49: // Return, Keypad Enter, Space
            if case .adjusting = state {
                confirmAdjustedRegion()
                return true
            }
            return false
        case 123, 124, 125, 126: // Arrow keys nudge selection in adjusting mode
            guard case .adjusting(let displayID, let rect, nil, _, _, _) = state,
                let entry = entry(for: displayID)
            else { return false }
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: CGSize
            switch event.keyCode {
            case 123: delta = CGSize(width: -step, height: 0)
            case 124: delta = CGSize(width: step, height: 0)
            case 125: delta = CGSize(width: 0, height: -step)
            default: delta = CGSize(width: 0, height: step)
            }
            let bounds = CGRect(origin: .zero, size: entry.screen.frame.size)
            let nudged = CaptureGeometry.adjustedRect(
                from: rect, handle: .move, delta: delta, within: bounds)
            state = .adjusting(
                displayID: displayID,
                localRect: nudged,
                activeHandle: nil,
                dragStartLocal: .zero,
                currentLocal: .zero,
                originalRect: nudged
            )
            syncViews()
            return true
        default:
            return false
        }
    }

    private func handleMouseMoved(localPoint: CGPoint, on displayID: CGDirectDisplayID) {
        switch state {
        case .hoveringWindow, .hoveringDisplay:
            if CFAbsoluteTimeGetCurrent() - lastWindowRefreshTime >= 0.25 {
                refreshVisibleWindows()
            }
            if displaySnapshots[displayID] == nil {
                refreshDisplaySnapshot(for: displayID)
            }
            updateHover(localPoint: localPoint, on: displayID)
            NSCursor.crosshair.set()
        case .adjusting(let activeDisplayID, let rect, nil, _, _, _):
            if displayID == activeDisplayID,
                let entry = entry(for: displayID),
                entry.view.isPointInActionBar(localPoint)
            {
                NSCursor.arrow.set()
            } else if displayID == activeDisplayID,
                let handle = CaptureGeometry.hitTest(point: localPoint, in: rect)
            {
                cursor(for: handle).set()
            } else {
                NSCursor.crosshair.set()
            }
        default:
            break
        }
    }

    private func handleMouseDown(localPoint: CGPoint, on displayID: CGDirectDisplayID) {
        if let entry = entry(for: displayID) {
            entry.panel.makeKey()
        }

        var wasAdjusting = false
        if case .adjusting(let activeDisplayID, let rect, nil, _, _, _) = state {
            wasAdjusting = true
            if displayID == activeDisplayID,
                let handle = CaptureGeometry.hitTest(point: localPoint, in: rect)
            {
                state = .adjusting(
                    displayID: displayID,
                    localRect: rect,
                    activeHandle: handle,
                    dragStartLocal: localPoint,
                    currentLocal: localPoint,
                    originalRect: rect
                )
                if handle == .move {
                    NSCursor.closedHand.set()
                } else {
                    refreshDisplaySnapshot(for: displayID)
                }
                syncViews()
                return
            }
            // Clicking outside cancels the adjusted region; dragging >= 5 pt starts a new region.
        }

        let hoveredWindow: WindowCandidate?
        if case .hoveringWindow(let win, let hoverID) = state, hoverID == displayID {
            hoveredWindow = win
        } else {
            hoveredWindow = nil
        }

        state = .pressing(
            displayID: displayID,
            anchorLocal: localPoint,
            hoveredWindow: hoveredWindow,
            fromAdjusting: wasAdjusting
        )
        // Do not flash-clear hover highlight until pointer actually drags >= 5 pt.
        if hoveredWindow == nil {
            syncViews()
        }
    }

    private func handleMouseDragged(localPoint: CGPoint, on displayID: CGDirectDisplayID) {
        switch state {
        case .pressing(let pressDisplayID, let anchor, _, _):
            guard pressDisplayID == displayID, let entry = entry(for: displayID) else { return }
            let clamped = CGPoint(
                x: min(max(0, localPoint.x), entry.screen.frame.width),
                y: min(max(0, localPoint.y), entry.screen.frame.height)
            )
            if hypot(clamped.x - anchor.x, clamped.y - anchor.y) >= 5 {
                state = .draggingNew(
                    displayID: pressDisplayID, anchorLocal: anchor, currentLocal: clamped)
                refreshDisplaySnapshot(for: pressDisplayID)
                syncViews()
            }

        case .draggingNew(let dragDisplayID, let anchor, _):
            guard dragDisplayID == displayID, let entry = entry(for: displayID) else { return }
            let clamped = CGPoint(
                x: min(max(0, localPoint.x), entry.screen.frame.width),
                y: min(max(0, localPoint.y), entry.screen.frame.height)
            )
            state = .draggingNew(
                displayID: dragDisplayID, anchorLocal: anchor, currentLocal: clamped)
            syncViews()

        case .adjusting(let adjDisplayID, _, let handle?, let dragStart, _, let originalRect):
            guard adjDisplayID == displayID, let entry = entry(for: displayID) else { return }
            let bounds = CGRect(origin: .zero, size: entry.screen.frame.size)
            let clamped = CGPoint(
                x: min(max(0, localPoint.x), bounds.width),
                y: min(max(0, localPoint.y), bounds.height)
            )
            let delta = CGSize(
                width: localPoint.x - dragStart.x,
                height: localPoint.y - dragStart.y
            )
            let updated = CaptureGeometry.adjustedRect(
                from: originalRect, handle: handle, delta: delta, within: bounds)
            state = .adjusting(
                displayID: adjDisplayID,
                localRect: updated,
                activeHandle: handle,
                dragStartLocal: dragStart,
                currentLocal: clamped,
                originalRect: originalRect
            )
            syncViews()

        default:
            break
        }
    }

    private func handleMouseUp(localPoint: CGPoint, on displayID: CGDirectDisplayID) {
        switch state {
        case .pressing(let pressDisplayID, let anchor, _, let fromAdjusting):
            guard pressDisplayID == displayID, let entry = entry(for: displayID) else { return }
            if fromAdjusting {
                // Single click outside an adjusted box returns cleanly to hover mode.
                updateHover(localPoint: anchor, on: pressDisplayID)
                NSCursor.crosshair.set()
            } else {
                confirmClickTarget(localPoint: anchor, on: entry)
            }

        case .draggingNew(let dragDisplayID, let anchor, _):
            guard dragDisplayID == displayID, let entry = entry(for: displayID) else { return }
            let clamped = CGPoint(
                x: min(max(0, localPoint.x), entry.screen.frame.width),
                y: min(max(0, localPoint.y), entry.screen.frame.height)
            )
            let distance = hypot(clamped.x - anchor.x, clamped.y - anchor.y)
            let rect = CaptureGeometry.normalizedRect(from: anchor, to: clamped)

            if distance < 5 || rect.width < 12 || rect.height < 12 {
                // Single click without meaningful drag → select hovered window or display immediately.
                confirmClickTarget(localPoint: clamped, on: entry)
            } else {
                // Dragged custom region → enter adjustable state with Record / Cancel controls.
                state = .adjusting(
                    displayID: dragDisplayID,
                    localRect: rect,
                    activeHandle: nil,
                    dragStartLocal: .zero,
                    currentLocal: .zero,
                    originalRect: rect
                )
                syncViews()
                NSCursor.arrow.set()
            }

        case .adjusting(let adjDisplayID, let rect, .some, _, _, _):
            state = .adjusting(
                displayID: adjDisplayID,
                localRect: rect,
                activeHandle: nil,
                dragStartLocal: .zero,
                currentLocal: .zero,
                originalRect: rect
            )
            syncViews()
            handleMouseMoved(localPoint: localPoint, on: displayID)

        default:
            break
        }
    }

    // MARK: - Hover & Confirmation

    private func updateHover(localPoint: CGPoint, on displayID: CGDirectDisplayID) {
        guard let entry = entry(for: displayID) else { return }
        let appKitPoint = CGPoint(
            x: entry.screen.frame.minX + localPoint.x,
            y: entry.screen.frame.minY + localPoint.y
        )
        if let win = windows.first(where: { $0.appKitFrame.contains(appKitPoint) }) {
            state = .hoveringWindow(win, displayID: displayID)
        } else {
            state = .hoveringDisplay(displayID: displayID)
        }
        syncViews()
    }

    private func confirmClickTarget(localPoint: CGPoint, on entry: ScreenEntry) {
        let appKitPoint = CGPoint(
            x: entry.screen.frame.minX + localPoint.x,
            y: entry.screen.frame.minY + localPoint.y
        )
        if let win = windows.first(where: { $0.appKitFrame.contains(appKitPoint) }) {
            finish(with: .window(windowID: win.windowID, frame: win.cgFrame))
        } else {
            let cgDisplayFrame = CaptureGeometry.appKitToCG(
                entry.screen.frame, primaryScreenHeight: primaryScreenHeight)
            finish(with: .display(displayID: entry.displayID, frame: cgDisplayFrame))
        }
    }

    private func confirmAdjustedRegion() {
        guard case .adjusting(let displayID, let localRect, _, _, _, _) = state,
            let entry = entry(for: displayID)
        else {
            return
        }
        let appKitGlobalRect = CGRect(
            x: entry.screen.frame.minX + localRect.minX,
            y: entry.screen.frame.minY + localRect.minY,
            width: localRect.width,
            height: localRect.height
        )
        let cgGlobalRect = CaptureGeometry.appKitToCG(
            appKitGlobalRect, primaryScreenHeight: primaryScreenHeight)
        finish(with: .region(displayID: displayID, globalRect: cgGlobalRect))
    }

    private func finish(with selection: CaptureSelection?) {
        guard isActive else { return }
        isActive = false

        pendingResumeWorkItem?.cancel()
        pendingResumeWorkItem = nil
        pendingSettleWorkItem?.cancel()
        pendingSettleWorkItem = nil
        snapshotTask?.cancel()
        snapshotTask = nil
        displaySnapshots.removeAll()
        isOccluded = false

        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for observer in occlusionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        occlusionObservers.removeAll()
        if let activateAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activateAppObserver)
            self.activateAppObserver = nil
        }
        if let spaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceChangeObserver)
            self.spaceChangeObserver = nil
        }

        for entry in entries {
            entry.panel.orderOut(nil)
            entry.panel.close()
        }
        entries.removeAll()
        windows.removeAll()
        NSCursor.arrow.set()

        let callback = onComplete
        onComplete = nil
        callback?(selection)
    }

    // MARK: - View Sync

    private func syncViews() {
        for entry in entries {
            let renderState: SelectionOverlayView.RenderState
            let screenBounds = CGRect(origin: .zero, size: entry.screen.frame.size)
            let scale = entry.screen.backingScaleFactor

            switch state {
            case .hoveringWindow(let win, let activeID) where activeID == entry.displayID:
                let localWin = CGRect(
                    x: win.appKitFrame.minX - entry.screen.frame.minX,
                    y: win.appKitFrame.minY - entry.screen.frame.minY,
                    width: win.appKitFrame.width,
                    height: win.appKitFrame.height
                ).intersection(screenBounds)
                if !localWin.isNull {
                    let dims = CaptureGeometry.evenPixelDimensions(for: localWin, scale: scale)
                    let label = win.ownerName.isEmpty ? "Window" : win.ownerName
                    renderState = .hoveredWindow(
                        rect: localWin,
                        badge: "\(label) · \(dims.width) × \(dims.height)",
                        hint: "Click window to record  ·  Drag for region  ·  Esc to cancel"
                    )
                } else {
                    renderState = .dimOnly
                }

            case .hoveringDisplay(let activeID) where activeID == entry.displayID:
                let dims = CaptureGeometry.evenPixelDimensions(for: screenBounds, scale: scale)
                renderState = .hoveredDisplay(
                    rect: screenBounds,
                    badge: "Display · \(dims.width) × \(dims.height)",
                    hint: "Click display to record  ·  Drag for region  ·  Esc to cancel"
                )

            case .pressing(let activeID, _, let hoveredWin, _) where activeID == entry.displayID:
                if let win = hoveredWin {
                    let localWin = CGRect(
                        x: win.appKitFrame.minX - entry.screen.frame.minX,
                        y: win.appKitFrame.minY - entry.screen.frame.minY,
                        width: win.appKitFrame.width,
                        height: win.appKitFrame.height
                    ).intersection(screenBounds)
                    if !localWin.isNull {
                        let dims = CaptureGeometry.evenPixelDimensions(for: localWin, scale: scale)
                        let label = win.ownerName.isEmpty ? "Window" : win.ownerName
                        renderState = .hoveredWindow(
                            rect: localWin,
                            badge: "\(label) · \(dims.width) × \(dims.height)",
                            hint: "Click window to record  ·  Drag for region  ·  Esc to cancel"
                        )
                    } else {
                        renderState = .dimOnly
                    }
                } else {
                    renderState = .dimOnly
                }

            case .draggingNew(let activeID, let anchor, let current)
                where activeID == entry.displayID:
                let rect = CaptureGeometry.normalizedRect(from: anchor, to: current)
                let dims = CaptureGeometry.evenPixelDimensions(for: rect, scale: scale)
                let loupe = makeLoupeState(focalLocal: current, on: entry)
                renderState = .draggingRegion(
                    rect: rect,
                    badge: "\(dims.width) × \(dims.height)",
                    loupe: loupe
                )

            case .adjusting(
                let activeID, let localRect, let activeHandle, _, let currentLocal, _)
                where activeID == entry.displayID:
                let dims = CaptureGeometry.evenPixelDimensions(for: localRect, scale: scale)
                let loupe: SelectionOverlayView.LoupeState?
                if let activeHandle,
                    let focal = CaptureGeometry.magnifierFocalPoint(
                        for: localRect, handle: activeHandle, cursor: currentLocal)
                {
                    loupe = makeLoupeState(focalLocal: focal, on: entry)
                } else {
                    loupe = nil
                }
                renderState = .adjustingRegion(
                    rect: localRect,
                    badge: "\(dims.width) × \(dims.height)",
                    showControls: activeHandle == nil,
                    loupe: loupe
                )

            default:
                renderState = .dimOnly
            }

            entry.view.renderState = renderState
        }
    }

    private func makeLoupeState(
        focalLocal: CGPoint, on entry: ScreenEntry
    ) -> SelectionOverlayView.LoupeState {
        let globalAppKit = CGPoint(
            x: entry.screen.frame.minX + focalLocal.x,
            y: entry.screen.frame.minY + focalLocal.y
        )
        let cgX = Int(globalAppKit.x.rounded())
        let cgY = Int((primaryScreenHeight - globalAppKit.y).rounded())
        return SelectionOverlayView.LoupeState(
            focalLocal: focalLocal,
            coordText: "(\(cgX), \(cgY))"
        )
    }

    private func entry(for displayID: CGDirectDisplayID) -> ScreenEntry? {
        entries.first { $0.displayID == displayID }
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
            ?? CGMainDisplayID()
    }

    private func cursor(for handle: CaptureGeometry.Handle) -> NSCursor {
        if #available(macOS 15.0, *) {
            switch handle {
            case .left:
                return .frameResize(position: .left, directions: .all)
            case .right:
                return .frameResize(position: .right, directions: .all)
            case .top:
                return .frameResize(position: .top, directions: .all)
            case .bottom:
                return .frameResize(position: .bottom, directions: .all)
            case .topLeft:
                return .frameResize(position: .topLeft, directions: .all)
            case .topRight:
                return .frameResize(position: .topRight, directions: .all)
            case .bottomLeft:
                return .frameResize(position: .bottomLeft, directions: .all)
            case .bottomRight:
                return .frameResize(position: .bottomRight, directions: .all)
            case .move:
                return .openHand
            }
        }
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .move:
            return .openHand
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            return .crosshair
        }
    }
}

// MARK: - Overlay Panel

private final class OverlayPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        // Use a minimal non-zero background color rather than `.clear` so WindowServer routes
        // mouse events across the entire overlay frame instead of passing clicks through the
        // transparent window-highlight cutout to underlying windows.
        backgroundColor = NSColor(white: 0, alpha: 0.004)
        hasShadow = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Overlay View

private final class SelectionOverlayView: NSView {
    struct LoupeState {
        let focalLocal: CGPoint
        let coordText: String
    }

    enum RenderState {
        case dimOnly
        case hoveredWindow(rect: CGRect, badge: String, hint: String)
        case hoveredDisplay(rect: CGRect, badge: String, hint: String)
        case draggingRegion(rect: CGRect, badge: String, loupe: LoupeState?)
        case adjustingRegion(rect: CGRect, badge: String, showControls: Bool, loupe: LoupeState?)
    }

    let screen: NSScreen
    let displayID: CGDirectDisplayID
    var snapshotImage: CGImage?

    var onMouseMoved: ((CGPoint) -> Void)?
    var onMouseDown: ((CGPoint) -> Void)?
    var onMouseDragged: ((CGPoint) -> Void)?
    var onMouseUp: ((CGPoint) -> Void)?
    var onRightClick: (() -> Void)?
    var onRecordClicked: (() -> Void)?
    var onCancelClicked: (() -> Void)?

    var renderState: RenderState = .dimOnly {
        didSet {
            updateActionBar()
            needsDisplay = true
        }
    }

    private var trackingArea: NSTrackingArea?
    private let actionBar = RegionActionBar()

    init(frame: NSRect, screen: NSScreen, displayID: CGDirectDisplayID) {
        self.screen = screen
        self.displayID = displayID
        super.init(frame: frame)

        actionBar.isHidden = true
        actionBar.onRecord = { [weak self] in self?.onRecordClicked?() }
        actionBar.onCancel = { [weak self] in self?.onCancelClicked?() }
        addSubview(actionBar)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp?(convert(event.locationInWindow, from: nil))
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    func isPointInActionBar(_ localPoint: CGPoint) -> Bool {
        !actionBar.isHidden && actionBar.frame.contains(localPoint)
    }

    private var currentBadgeFrame: CGRect = .zero

    private func updateActionBar() {
        switch renderState {
        case .adjustingRegion(let rect, let badge, let showControls, _):
            let badgeSize = measureBadgeSize(badge)
            let layout = CaptureGeometry.layoutChrome(
                for: rect,
                within: bounds,
                badgeSize: badgeSize,
                actionBarSize: showControls ? actionBar.intrinsicContentSize : nil
            )
            currentBadgeFrame = layout.badgeFrame
            if let barFrame = layout.actionBarFrame {
                actionBar.frame = barFrame
                actionBar.isHidden = false
            } else {
                actionBar.isHidden = true
            }

        case .hoveredWindow(let rect, let badge, _):
            actionBar.isHidden = true
            let layout = CaptureGeometry.layoutChrome(
                for: rect,
                within: bounds,
                badgeSize: measureBadgeSize(badge),
                actionBarSize: nil
            )
            currentBadgeFrame = layout.badgeFrame

        case .draggingRegion(let rect, let badge, _):
            actionBar.isHidden = true
            let layout = CaptureGeometry.layoutChrome(
                for: rect,
                within: bounds,
                badgeSize: measureBadgeSize(badge),
                actionBarSize: nil
            )
            currentBadgeFrame = layout.badgeFrame

        case .hoveredDisplay(_, let badge, _):
            actionBar.isHidden = true
            let size = measureBadgeSize(badge)
            currentBadgeFrame = CGRect(
                x: 20, y: (bounds.height - size.height - 46).rounded(),
                width: size.width, height: size.height
            )

        case .dimOnly:
            actionBar.isHidden = true
            currentBadgeFrame = .zero
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let scrimColor = NSColor.black.withAlphaComponent(0.38).cgColor

        switch renderState {
        case .dimOnly:
            ctx.setFillColor(scrimColor)
            ctx.fill(bounds)

        case .hoveredWindow(let rect, let badge, let hint):
            drawScrim(in: ctx, cutout: rect, cornerRadius: 10, scrimColor: scrimColor)
            drawWindowHighlight(in: ctx, rect: rect, cornerRadius: 10)
            drawBadge(badge, in: currentBadgeFrame)
            drawHintPill(hint)

        case .hoveredDisplay(let rect, let badge, let hint):
            // Light subtle tint with bright border around the active display
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.12).cgColor)
            ctx.fill(bounds)
            let inset = rect.insetBy(dx: 2, dy: 2)
            ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(4)
            ctx.stroke(inset)
            drawBadge(badge, in: currentBadgeFrame)
            drawHintPill(hint)

        case .draggingRegion(let rect, let badge, let loupe):
            if rect.width >= 2 && rect.height >= 2 {
                drawScrim(in: ctx, cutout: rect, cornerRadius: 0, scrimColor: scrimColor)
                drawRegionBorder(in: ctx, rect: rect, drawHandles: false)
                drawBadge(badge, in: currentBadgeFrame)
            } else {
                ctx.setFillColor(scrimColor)
                ctx.fill(bounds)
            }
            if let loupe {
                drawLoupe(in: ctx, state: loupe)
            }

        case .adjustingRegion(let rect, let badge, _, let loupe):
            drawScrim(in: ctx, cutout: rect, cornerRadius: 0, scrimColor: scrimColor)
            drawRegionBorder(in: ctx, rect: rect, drawHandles: true)
            drawBadge(badge, in: currentBadgeFrame)
            if let loupe {
                drawLoupe(in: ctx, state: loupe)
            }
        }
    }

    private func drawScrim(
        in ctx: CGContext, cutout: CGRect, cornerRadius: CGFloat, scrimColor: CGColor
    ) {
        ctx.saveGState()
        let path = CGMutablePath()
        path.addRect(bounds)
        if cornerRadius > 0 {
            let r = min(cornerRadius, min(cutout.width, cutout.height) / 2)
            path.addRoundedRect(in: cutout, cornerWidth: r, cornerHeight: r)
        } else {
            path.addRect(cutout)
        }
        ctx.addPath(path)
        ctx.setFillColor(scrimColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }

    private func drawWindowHighlight(in ctx: CGContext, rect: CGRect, cornerRadius: CGFloat) {
        ctx.saveGState()
        let r = min(cornerRadius, min(rect.width, rect.height) / 2)
        let borderRect = rect.insetBy(dx: 1, dy: 1)
        let path = CGPath(roundedRect: borderRect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(2.5)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawRegionBorder(in ctx: CGContext, rect: CGRect, drawHandles: Bool) {
        ctx.saveGState()
        // Clamp border stroke within view bounds so edge-hugging selections stay fully visible.
        let safeBounds = bounds.insetBy(dx: 1.5, dy: 1.5)
        let strokeRect = CGRect(
            x: max(safeBounds.minX, rect.minX),
            y: max(safeBounds.minY, rect.minY),
            width: max(
                1, min(safeBounds.maxX, rect.maxX) - max(safeBounds.minX, rect.minX)),
            height: max(
                1, min(safeBounds.maxY, rect.maxY) - max(safeBounds.minY, rect.minY))
        )

        // Subtle dark dashed halo so white dashed border stays crisp on light-mode windows
        // and matches the live recording border seamlessly.
        let dashLengths: [CGFloat] = [5, 4]
        ctx.setLineDash(phase: 0, lengths: dashLengths)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(2.5)
        ctx.stroke(strokeRect)

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(strokeRect)
        ctx.setLineDash(phase: 0, lengths: [])

        if drawHandles {
            let points = [
                CGPoint(x: rect.minX, y: rect.maxY),
                CGPoint(x: rect.midX, y: rect.maxY),
                CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.maxX, y: rect.midY),
                CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.midX, y: rect.minY),
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.minX, y: rect.midY),
            ]
            let radius: CGFloat = 4.5
            let pad = radius + 1
            for rawPoint in points {
                let cx = min(max(pad, rawPoint.x), bounds.width - pad)
                let cy = min(max(pad, rawPoint.y), bounds.height - pad)
                let circle = CGRect(
                    x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fillEllipse(in: circle)
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
                ctx.setLineWidth(1)
                ctx.strokeEllipse(in: circle)
            }
        }
        ctx.restoreGState()
    }

    private func badgeAttributes() -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
    }

    private func measureBadgeSize(_ text: String) -> CGSize {
        let str = NSAttributedString(string: text, attributes: badgeAttributes())
        let textSize = str.size()
        return CGSize(width: ceil(textSize.width) + 16, height: ceil(textSize.height) + 8)
    }

    private func drawBadge(_ text: String, in pillRect: CGRect) {
        guard !pillRect.isEmpty else { return }
        let str = NSAttributedString(string: text, attributes: badgeAttributes())
        drawPill(in: pillRect, attributedString: str, textSize: str.size())
    }

    private func drawHintPill(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let textSize = str.size()
        let pillW = ceil(textSize.width) + 24
        let pillH = ceil(textSize.height) + 12

        let x = ((bounds.width - pillW) / 2).rounded()
        let y = (bounds.height - pillH - 46).rounded()
        let pillRect = CGRect(x: x, y: y, width: pillW, height: pillH)
        drawPill(in: pillRect, attributedString: str, textSize: textSize)
    }

    private func drawPill(in rect: CGRect, attributedString: NSAttributedString, textSize: CGSize) {
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor(white: 0.1, alpha: 0.84).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        path.lineWidth = 1
        path.stroke()

        let textPoint = CGPoint(
            x: rect.minX + (rect.width - textSize.width) / 2,
            y: rect.minY + (rect.height - textSize.height) / 2
        )
        attributedString.draw(at: textPoint)
    }

    private func drawLoupe(in ctx: CGContext, state: LoupeState) {
        let loupeSize = CGSize(width: 136, height: 132)
        let footerHeight: CGFloat = 28
        let loupeRect = CaptureGeometry.layoutLoupe(
            near: state.focalLocal,
            within: bounds,
            loupeSize: loupeSize,
            badgeFrame: currentBadgeFrame
        )
        let viewportRect = CGRect(
            x: loupeRect.minX,
            y: loupeRect.minY + footerHeight,
            width: loupeRect.width,
            height: loupeRect.height - footerHeight
        )
        let footerRect = CGRect(
            x: loupeRect.minX,
            y: loupeRect.minY,
            width: loupeRect.width,
            height: footerHeight
        )

        let cornerRadius: CGFloat = 8
        let cardPath = CGPath(
            roundedRect: loupeRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
            transform: nil)

        // Subtle card shadow
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4), blur: 14,
            color: NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.addPath(cardPath)
        ctx.setFillColor(NSColor(white: 0.1, alpha: 0.96).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        // Clipped interior
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()

        // Pixel viewport background (shows dark charcoal for out-of-bounds margin at screen edges)
        ctx.setFillColor(NSColor(white: 0.08, alpha: 1.0).cgColor)
        ctx.fill(viewportRect)

        if let snapshot = snapshotImage, bounds.width > 0, bounds.height > 0 {
            let scaleX = CGFloat(snapshot.width) / bounds.width
            let scaleY = CGFloat(snapshot.height) / bounds.height
            let samplePointsW: CGFloat = 17
            let samplePointsH: CGFloat = 13
            let cropW = samplePointsW * scaleX
            let cropH = samplePointsH * scaleY
            let focalPxX = state.focalLocal.x * scaleX
            let focalPxY = (bounds.height - state.focalLocal.y) * scaleY

            let desiredCrop = CGRect(
                x: focalPxX - cropW / 2,
                y: focalPxY - cropH / 2,
                width: cropW,
                height: cropH
            )
            let imageBounds = CGRect(
                x: 0, y: 0, width: CGFloat(snapshot.width), height: CGFloat(snapshot.height))
            let validCrop = desiredCrop.intersection(imageBounds).integral

            if !validCrop.isEmpty, let cropped = snapshot.cropping(to: validCrop) {
                let destX =
                    viewportRect.minX
                    + ((validCrop.minX - desiredCrop.minX) / desiredCrop.width) * viewportRect.width
                let destW = (validCrop.width / desiredCrop.width) * viewportRect.width
                let destMinY =
                    viewportRect.maxY
                    - ((validCrop.maxY - desiredCrop.minY) / desiredCrop.height)
                    * viewportRect.height
                let destH = (validCrop.height / desiredCrop.height) * viewportRect.height
                let destRect = CGRect(x: destX, y: destMinY, width: destW, height: destH)

                ctx.interpolationQuality = .none
                ctx.draw(cropped, in: destRect)
            }
        }

        // Crosshair framing the exact center pixel
        let midX = viewportRect.midX.rounded()
        let midY = viewportRect.midY.rounded()
        let centerBox = CGRect(x: midX - 4, y: midY - 4, width: 8, height: 8)
        let accent = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor

        ctx.setStrokeColor(accent)
        ctx.setLineWidth(1)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: viewportRect.minX, y: midY + 0.5))
        ctx.addLine(to: CGPoint(x: centerBox.minX, y: midY + 0.5))
        ctx.move(to: CGPoint(x: centerBox.maxX, y: midY + 0.5))
        ctx.addLine(to: CGPoint(x: viewportRect.maxX, y: midY + 0.5))
        ctx.move(to: CGPoint(x: midX + 0.5, y: viewportRect.minY))
        ctx.addLine(to: CGPoint(x: midX + 0.5, y: centerBox.minY))
        ctx.move(to: CGPoint(x: midX + 0.5, y: centerBox.maxY))
        ctx.addLine(to: CGPoint(x: midX + 0.5, y: viewportRect.maxY))
        ctx.strokePath()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(centerBox.insetBy(dx: 0.5, dy: 0.5))

        // Footer bar + divider
        ctx.setFillColor(NSColor(white: 0.11, alpha: 0.96).cgColor)
        ctx.fill(footerRect)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
        ctx.setLineWidth(1)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: footerRect.minX, y: footerRect.maxY + 0.5))
        ctx.addLine(to: CGPoint(x: footerRect.maxX, y: footerRect.maxY + 0.5))
        ctx.strokePath()

        let coordAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let coordStr = NSAttributedString(string: state.coordText, attributes: coordAttrs)
        let coordSize = coordStr.size()
        coordStr.draw(
            at: CGPoint(
                x: (footerRect.midX - coordSize.width / 2).rounded(),
                y: (footerRect.midY - coordSize.height / 2).rounded()
            ))

        ctx.restoreGState()

        // Crisp card outer stroke
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
    }
}

// MARK: - Floating Action Bar

private final class RegionActionBar: NSView {
    var onRecord: (() -> Void)?
    var onCancel: (() -> Void)?

    private let recordButton = NSButton()
    private let cancelButton = NSButton()

    override var intrinsicContentSize: NSSize {
        NSSize(width: 178, height: 36)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.92).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        recordButton.title = "Record"
        recordButton.image = NSImage(
            systemSymbolName: "record.circle.fill", accessibilityDescription: "Record")
        recordButton.imagePosition = .imageLeading
        recordButton.bezelStyle = .rounded
        recordButton.contentTintColor = .systemRed
        recordButton.controlSize = .regular
        recordButton.target = self
        recordButton.action = #selector(handleRecord)
        recordButton.frame = NSRect(x: 8, y: 4, width: 92, height: 28)

        cancelButton.title = "Cancel"
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.target = self
        cancelButton.action = #selector(handleCancel)
        cancelButton.frame = NSRect(x: 104, y: 4, width: 66, height: 28)

        addSubview(recordButton)
        addSubview(cancelButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {}

    @objc private func handleRecord() { onRecord?() }
    @objc private func handleCancel() { onCancel?() }
}

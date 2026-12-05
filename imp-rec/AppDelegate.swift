import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let recorder = ScreenRecorder()
    private let selectionOverlay = CaptureSelectionOverlay()
    private let recordingBorderOverlay = RecordingBorderOverlay()
    private var isCheckingPermission = false
    private var editorWindow: NSWindow?
    private var editorWindowDelegate: WindowCloseDelegate?
    private var editorState: EditorState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        cleanupStaleTempRecordings()
        setupStatusItem()

        presentSelection()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !recorder.isRecording && !selectionOverlay.isPresenting {
            presentSelection()
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        selectionOverlay.cancel()
        recordingBorderOverlay.hide()
        if let tempURL = editorState?.videoURL {
            editorState?.cleanup()
            try? FileManager.default.removeItem(at: tempURL)
        }
        if recorder.isRecording {
            recorder.cancelRecording()
        }
    }

    private func cleanupStaleTempRecordings() {
        let tmpDir = FileManager.default.temporaryDirectory
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: tmpDir, includingPropertiesForKeys: nil)
        else { return }

        let stale = entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("imp-rec-") && name.hasSuffix(".mov")
        }
        guard !stale.isEmpty else { return }

        DispatchQueue.global(qos: .utility).async {
            for url in stale {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private let iconConfig = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let icon = NSImage(
                systemSymbolName: "record.circle", accessibilityDescription: "ImpRec")?
                .withSymbolConfiguration(iconConfig)
            icon?.isTemplate = true
            button.image = icon
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            showMenu()
        } else {
            toggleRecording()
        }
    }

    private func toggleRecording() {
        if recorder.isRecording {
            Task { @MainActor in
                recordingBorderOverlay.hide()
                updateIcon(recording: false)
                let url = await recorder.stopRecording()
                if let url {
                    showEditor(with: url)
                }
            }
        } else if selectionOverlay.isPresenting {
            selectionOverlay.cancel()
        } else {
            presentSelection()
        }
    }

    private func presentSelection() {
        guard !recorder.isRecording, !isCheckingPermission else { return }

        if CGPreflightScreenCaptureAccess() {
            presentOverlay()
            return
        }

        isCheckingPermission = true
        Task { @MainActor in
            defer { isCheckingPermission = false }
            if (try? await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)) != nil
            {
                presentOverlay()
            }
        }
    }

    private func presentOverlay() {
        selectionOverlay.present { [weak self] selection in
            guard let self, let selection else { return }
            Task { @MainActor in
                switch selection {
                case .region(let displayID, let globalRect):
                    self.recordingBorderOverlay.show(
                        displayID: displayID, cgGlobalRect: globalRect)
                case .window(_, let frame):
                    self.recordingBorderOverlay.show(forWindowFrame: frame)
                case .display:
                    break
                }
                await self.recorder.startRecording(selection: selection)
                if self.recorder.isRecording {
                    if let region = self.recorder.activeCaptureRegion {
                        self.recordingBorderOverlay.show(
                            displayID: region.displayID, cgGlobalRect: region.globalRect)
                    } else {
                        self.recordingBorderOverlay.hide()
                    }
                    self.updateIcon(recording: true)
                } else {
                    self.recordingBorderOverlay.hide()
                }
            }
        }
    }

    private func updateIcon(recording: Bool) {
        let symbolName = recording ? "stop.circle" : "record.circle"
        let icon = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ImpRec")?
            .withSymbolConfiguration(iconConfig)
        icon?.isTemplate = true
        statusItem.button?.image = icon
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(
            NSMenuItem(
                title: "About ImpRec", action: #selector(openAbout),
                keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(
            NSMenuItem(
                title: "Quit ImpRec", action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"))
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openAbout() {
        NSWorkspace.shared.open(URL(string: "https://github.com/rxliuli/imp-rec")!)
    }

    private func showEditor(with videoURL: URL) {
        if editorWindow != nil {
            closeEditor()
        }

        let state = EditorState(videoURL: videoURL)
        editorState = state

        let closeDelegate = WindowCloseDelegate { [weak self] in
            self?.closeEditor()
        }
        editorWindowDelegate = closeDelegate

        let editorView = EditorView(state: state) { [weak self] in
            self?.closeEditor()
        }

        // Read video dimensions for window sizing
        let asset = AVURLAsset(url: videoURL)
        var windowWidth: CGFloat = 660
        var windowHeight: CGFloat = 500
        let controlsHeight: CGFloat = 80

        if let track = asset.tracks(withMediaType: .video).first {
            let size = track.naturalSize.applying(track.preferredTransform)
            let videoW = abs(size.width)
            let videoH = abs(size.height)

            let maxW: CGFloat = 900
            let maxH: CGFloat = 700
            let scale = min(maxW / videoW, maxH / videoH, 1.0)

            windowWidth = videoW * scale
            windowHeight = videoH * scale + controlsHeight
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ImpRec"
        window.contentView = NSHostingView(rootView: editorView)
        window.delegate = closeDelegate
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        editorWindow = window
    }

    private func closeEditor() {
        let tempURL = editorState?.videoURL
        editorState?.cleanup()
        editorWindow?.orderOut(nil)
        let window = editorWindow
        editorWindow = nil
        editorWindowDelegate = nil
        editorState = nil
        DispatchQueue.main.async {
            window?.contentView = nil
            if let tempURL {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
    }
}

class WindowCloseDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    init(_ onClose: @escaping () -> Void) { self.onClose = onClose }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose()
        return false
    }
}

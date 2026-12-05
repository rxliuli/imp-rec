import AppKit
import AVFoundation
import CoreMedia
import Foundation
import OSLog
import ScreenCaptureKit

private let logger = Logger(subsystem: "com.rxliuli.imp-rec", category: "ScreenRecorder")

@MainActor
class ScreenRecorder: ObservableObject {
    @Published private(set) var isRecording = false

    private var stream: SCStream?
    private var streamOutput: RecordingStreamOutput?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var windowTrackingTask: Task<Void, Never>?
    private(set) var outputURL: URL?

    private let captureQueue = DispatchQueue(
        label: "com.rxliuli.imp-rec.capture", qos: .userInitiated)

    func startRecording(selection: CaptureSelection) async {
        guard !isRecording else { return }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)
            let selfPID = ProcessInfo.processInfo.processIdentifier

            switch selection {
            case .window(let windowID, _):
                guard let targetWindow = content.windows.first(where: { $0.windowID == windowID })
                else {
                    logger.warning("Selected window \(windowID) is no longer available")
                    return
                }
                if let cropped = await makeDisplayCroppedCapture(
                    for: targetWindow, in: content, fallbackScale: 2)
                {
                    do {
                        try await startStream(
                            filter: cropped.filter,
                            config: cropped.config,
                            width: cropped.width,
                            height: cropped.height,
                            cornerMask: cropped.cornerMask
                        )
                        logger.notice(
                            "Started overlay single-window capture \(cropped.width)x\(cropped.height) excluded=\(cropped.excludedCount) cornerRemaps=\(cropped.cornerMask?.remaps.count ?? 0)"
                        )
                        startWindowTracking(
                            windowID: cropped.windowID,
                            displayFrame: cropped.displayFrame,
                            baseConfig: cropped.config
                        )
                        return
                    } catch {
                        logger.warning(
                            "Display-cropped overlay capture failed, falling back to window filter: \(error.localizedDescription, privacy: .public)"
                        )
                        cleanup(removeOutputFile: true)
                    }
                }
                let fallbackFilter = SCContentFilter(desktopIndependentWindow: targetWindow)
                await startWindowFilterFallback(fallbackFilter)

            case .region(let displayID, let globalRect):
                guard
                    let display = resolveDisplay(
                        displayID: displayID, rect: globalRect, in: content.displays)
                else {
                    logger.warning("Could not resolve display \(displayID) for region capture")
                    return
                }
                let visibleFrame = globalRect.intersection(display.frame)
                guard !visibleFrame.isNull, visibleFrame.width >= 2, visibleFrame.height >= 2 else {
                    logger.warning("Selected region has empty intersection with display")
                    return
                }

                let displayFilter = makeSelfExcludingDisplayFilter(
                    display: display, in: content, selfPID: selfPID)
                let scale = resolveScale(for: displayFilter, displayID: display.displayID)
                let (width, height, sourceRect) = computeSnappedCrop(
                    visibleFrame: visibleFrame, displayFrame: display.frame, scale: scale)

                let config = makeBaseConfiguration(width: width, height: height)
                config.sourceRect = sourceRect

                try await startStream(
                    filter: displayFilter,
                    config: config,
                    width: width,
                    height: height
                )
                logger.notice(
                    "Started region capture \(width)x\(height) sourceRect=(\(sourceRect.origin.x),\(sourceRect.origin.y),\(sourceRect.width),\(sourceRect.height))"
                )

            case .display(let displayID, let fallbackRect):
                guard
                    let display = resolveDisplay(
                        displayID: displayID, rect: fallbackRect, in: content.displays)
                else {
                    logger.warning("Could not resolve display \(displayID) for display capture")
                    return
                }
                let displayFilter = makeSelfExcludingDisplayFilter(
                    display: display, in: content, selfPID: selfPID)
                let scale = resolveScale(for: displayFilter, displayID: display.displayID)
                let width = max(2, Int((display.frame.width * scale).rounded()) & ~1)
                let height = max(2, Int((display.frame.height * scale).rounded()) & ~1)
                let config = makeBaseConfiguration(width: width, height: height)

                try await startStream(
                    filter: displayFilter,
                    config: config,
                    width: width,
                    height: height
                )
                logger.notice("Started display capture \(width)x\(height) displayID=\(display.displayID)")
            }
        } catch {
            logger.error("Failed to start selection recording: \(error.localizedDescription, privacy: .public)")
            cleanup(removeOutputFile: true)
        }
    }

    private func makeSelfExcludingDisplayFilter(
        display: SCDisplay, in content: SCShareableContent, selfPID: pid_t
    ) -> SCContentFilter {
        if let selfApp = content.applications.first(where: { $0.processID == selfPID }) {
            return SCContentFilter(
                display: display, excludingApplications: [selfApp], exceptingWindows: [])
        }
        let excludedSelf = content.windows.filter {
            $0.owningApplication?.processID == selfPID
        }
        return SCContentFilter(display: display, excludingWindows: excludedSelf)
    }

    private func startWindowFilterFallback(_ filter: SCContentFilter) async {
        do {
            let (width, height) = resolveDimensions(for: filter)
            let config = makeBaseConfiguration(width: width, height: height)
            let streamCornerMaskScale = CGFloat(
                filter.pointPixelScale > 0 ? filter.pointPixelScale : 2)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.ignoreShadowsSingleWindow = true
            config.shouldBeOpaque = false
            try await startStream(
                filter: filter,
                config: config,
                width: width,
                height: height,
                streamCornerMaskScale: streamCornerMaskScale
            )
            logger.notice("Started window-filter fallback capture \(width)x\(height)")
        } catch {
            logger.error("Failed to start recording: \(error.localizedDescription, privacy: .public)")
            cleanup(removeOutputFile: true)
        }
    }

    func stopRecording() async -> URL? {
        guard isRecording else { return nil }

        windowTrackingTask?.cancel()
        windowTrackingTask = nil

        do {
            try await stream?.stopCapture()
        } catch {
            print("Failed to stop capture: \(error)")
        }

        stream = nil
        streamOutput = nil

        if assetWriter?.status == .writing {
            videoInput?.markAsFinished()
            await assetWriter?.finishWriting()
        }

        let url = outputURL
        cleanup(removeOutputFile: false)
        return url
    }

    func cancelRecording() {
        guard isRecording else { return }
        cleanup(removeOutputFile: true)
    }

    // MARK: - Private

    private func startStream(
        filter: SCContentFilter,
        config: SCStreamConfiguration,
        width: Int,
        height: Int,
        cornerMask: WindowCornerMask? = nil,
        streamCornerMaskScale: CGFloat? = nil
    ) async throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let fileName = "imp-rec-\(formatter.string(from: Date())).mov"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        outputURL = url

        let writer = try AVAssetWriter(url: url, fileType: .mov)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true
        writer.add(input)

        var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
        let needsAdaptor = (cornerMask != nil && !(cornerMask?.isEmpty ?? true))
            || streamCornerMaskScale != nil
        if needsAdaptor {
            let sourceAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: sourceAttributes
            )
        }

        writer.startWriting()

        assetWriter = writer
        videoInput = input

        let output = RecordingStreamOutput(
            assetWriter: writer,
            videoInput: input,
            pixelBufferAdaptor: pixelBufferAdaptor,
            cornerMask: cornerMask,
            streamCornerMaskScale: streamCornerMaskScale
        )
        streamOutput = output

        let scStream = SCStream(filter: filter, configuration: config, delegate: nil)
        try scStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: captureQueue)
        try await scStream.startCapture()

        stream = scStream
        isRecording = true
    }

    private func makeBaseConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.capturesAudio = false
        return config
    }

    private func resolveDimensions(for filter: SCContentFilter) -> (Int, Int) {
        var width = Int((filter.contentRect.width * CGFloat(filter.pointPixelScale)).rounded())
        var height = Int((filter.contentRect.height * CGFloat(filter.pointPixelScale)).rounded())

        if width <= 0 || height <= 0 {
            let scale = Int(NSScreen.main?.backingScaleFactor ?? 2)
            let screen = NSScreen.main ?? NSScreen.screens[0]
            width = Int(screen.frame.width) * scale
            height = Int(screen.frame.height) * scale
        }

        // H.264 requires even dimensions
        width = max(2, width & ~1)
        height = max(2, height & ~1)
        return (width, height)
    }

    private struct DisplayCroppedCapture {
        let filter: SCContentFilter
        let config: SCStreamConfiguration
        let width: Int
        let height: Int
        let displayFrame: CGRect
        let windowID: CGWindowID
        let excludedCount: Int
        let cornerMask: WindowCornerMask?
    }

    private func makeDisplayCroppedCapture(
        for targetWindow: SCWindow,
        in content: SCShareableContent,
        fallbackScale: Float
    ) async -> DisplayCroppedCapture? {
        let windowFrame = targetWindow.frame
        guard
            let display = content.displays.max(by: { a, b in
                let ia = a.frame.intersection(windowFrame)
                let ib = b.frame.intersection(windowFrame)
                let areaA = ia.isNull ? 0 : ia.width * ia.height
                let areaB = ib.isNull ? 0 : ib.width * ib.height
                return areaA < areaB
            })
        else { return nil }

        let visibleFrame = windowFrame.intersection(display.frame)
        guard !visibleFrame.isNull, visibleFrame.width >= 2, visibleFrame.height >= 2 else {
            return nil
        }

        // Exclude normal windows of other apps stacked above targetWindow, while keeping
        // desktop + windows behind targetWindow (needed for Liquid Glass / backdrop blur)
        // and same-app popups/menus/child windows.
        var excludedWindows: [SCWindow] = []
        let targetPID = targetWindow.owningApplication?.processID
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let above = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnlyAbove: targetWindow)
        {
            excludedWindows = above.windows.filter { w in
                guard w.windowID != targetWindow.windowID else { return false }
                let pid = w.owningApplication?.processID
                if pid == selfPID { return true }
                if let targetPID, pid == targetPID { return false }
                return w.windowLayer == 0
            }
        }

        let displayFilter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let rawScale =
            displayFilter.pointPixelScale > 0
            ? displayFilter.pointPixelScale : fallbackScale
        let scale = CGFloat(rawScale > 0 ? rawScale : 2)
        let (width, height, sourceRect) = computeSnappedCrop(
            visibleFrame: visibleFrame, displayFrame: display.frame, scale: scale)

        let config = makeBaseConfiguration(width: width, height: height)
        config.sourceRect = sourceRect

        let capturedRect = CGRect(
            x: display.frame.origin.x + sourceRect.origin.x,
            y: display.frame.origin.y + sourceRect.origin.y,
            width: sourceRect.width,
            height: sourceRect.height
        )
        let cornerMask = await WindowCornerMask.capture(
            for: targetWindow,
            capturedRect: capturedRect,
            outputWidth: width,
            outputHeight: height,
            scale: scale
        )
        if cornerMask != nil {
            config.pixelFormat = kCVPixelFormatType_32BGRA
        }

        return DisplayCroppedCapture(
            filter: displayFilter,
            config: config,
            width: width,
            height: height,
            displayFrame: display.frame,
            windowID: targetWindow.windowID,
            excludedCount: excludedWindows.count,
            cornerMask: cornerMask
        )
    }

    private func resolveDisplay(
        displayID: CGDirectDisplayID,
        rect: CGRect,
        in displays: [SCDisplay]
    ) -> SCDisplay? {
        if let exact = displays.first(where: { $0.displayID == displayID }) {
            return exact
        }
        return displays.max(by: { a, b in
            let ia = a.frame.intersection(rect)
            let ib = b.frame.intersection(rect)
            let areaA = ia.isNull ? 0 : ia.width * ia.height
            let areaB = ib.isNull ? 0 : ib.width * ib.height
            return areaA < areaB
        })
    }

    private func resolveScale(for filter: SCContentFilter, displayID: CGDirectDisplayID) -> CGFloat {
        if filter.pointPixelScale > 0 {
            return CGFloat(filter.pointPixelScale)
        }
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
                == displayID
        }) {
            return screen.backingScaleFactor
        }
        return NSScreen.main?.backingScaleFactor ?? 2
    }

    private func computeSnappedCrop(
        visibleFrame: CGRect,
        displayFrame: CGRect,
        scale: CGFloat
    ) -> (width: Int, height: Int, sourceRect: CGRect) {
        let width = max(2, Int((visibleFrame.width * scale).rounded()) & ~1)
        let height = max(2, Int((visibleFrame.height * scale).rounded()) & ~1)

        // Snap sourceRect size to exact even pixel dimensions to avoid fractional resampling
        let snappedW = min(displayFrame.width, CGFloat(width) / scale)
        let snappedH = min(displayFrame.height, CGFloat(height) / scale)
        let localX = min(
            max(0, visibleFrame.origin.x - displayFrame.origin.x),
            max(0, displayFrame.width - snappedW)
        )
        let localY = min(
            max(0, visibleFrame.origin.y - displayFrame.origin.y),
            max(0, displayFrame.height - snappedH)
        )
        return (width, height, CGRect(x: localX, y: localY, width: snappedW, height: snappedH))
    }

    private func startWindowTracking(
        windowID: CGWindowID,
        displayFrame: CGRect,
        baseConfig: SCStreamConfiguration
    ) {
        let fixedWidth = baseConfig.sourceRect.width
        let fixedHeight = baseConfig.sourceRect.height
        var lastRect = baseConfig.sourceRect

        windowTrackingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self, let stream = self.stream else { break }
                guard let bounds = Self.currentWindowBounds(windowID: windowID) else { continue }

                let maxX = max(0, displayFrame.width - fixedWidth)
                let maxY = max(0, displayFrame.height - fixedHeight)
                let localX = min(max(0, bounds.origin.x - displayFrame.origin.x), maxX)
                let localY = min(max(0, bounds.origin.y - displayFrame.origin.y), maxY)
                let newRect = CGRect(x: localX, y: localY, width: fixedWidth, height: fixedHeight)

                if abs(newRect.origin.x - lastRect.origin.x) >= 0.5
                    || abs(newRect.origin.y - lastRect.origin.y) >= 0.5
                {
                    lastRect = newRect
                    baseConfig.sourceRect = newRect
                    try? await stream.updateConfiguration(baseConfig)
                }
            }
        }
    }

    private static func currentWindowBounds(windowID: CGWindowID) -> CGRect? {
        guard
            let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID)
                as? [[String: Any]],
            let dict = info.first?[kCGWindowBounds as String] as? NSDictionary
        else { return nil }
        return CGRect(dictionaryRepresentation: dict as CFDictionary)
    }

    private func cleanup(removeOutputFile: Bool) {
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        stream = nil
        streamOutput = nil
        if removeOutputFile {
            assetWriter?.cancelWriting()
        }
        assetWriter = nil
        videoInput = nil
        if removeOutputFile, let url = outputURL {
            try? FileManager.default.removeItem(at: url)
        }
        outputURL = nil
        isRecording = false
    }
}

class RecordingStreamOutput: NSObject, SCStreamOutput {
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var cornerMask: WindowCornerMask?
    private var pendingStreamMaskScale: CGFloat?
    private var sessionStarted = false

    init(
        assetWriter: AVAssetWriter,
        videoInput: AVAssetWriterInput,
        pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor? = nil,
        cornerMask: WindowCornerMask? = nil,
        streamCornerMaskScale: CGFloat? = nil
    ) {
        self.assetWriter = assetWriter
        self.videoInput = videoInput
        self.pixelBufferAdaptor = pixelBufferAdaptor
        self.cornerMask = cornerMask
        self.pendingStreamMaskScale = cornerMask == nil ? streamCornerMaskScale : nil
    }

    func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
            sampleBuffer.isValid,
            CMSampleBufferDataIsReady(sampleBuffer)
        else { return }

        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            let statusRaw = attachments.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: statusRaw),
            status == .complete
        else {
            return
        }

        guard assetWriter.status == .writing else { return }

        if !sessionStarted {
            assetWriter.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
            sessionStarted = true
        }

        guard videoInput.isReadyForMoreMediaData else { return }

        if let scale = pendingStreamMaskScale,
            let srcBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        {
            pendingStreamMaskScale = nil
            let detected = WindowCornerMask.build(from: srcBuffer, scale: scale)
            if !detected.isEmpty {
                cornerMask = detected
                logger.notice(
                    "Detected \(detected.remaps.count) stream corner remaps from picker-filter alpha"
                )
            }
        }

        if let cornerMask,
            let pixelBufferAdaptor,
            let srcBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
            let pool = pixelBufferAdaptor.pixelBufferPool
        {
            var dstBufferOpt: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(
                kCFAllocatorDefault, pool, &dstBufferOpt)
            if status == kCVReturnSuccess, let dstBuffer = dstBufferOpt {
                CVBufferPropagateAttachments(srcBuffer, dstBuffer)
                if cornerMask.apply(from: srcBuffer, to: dstBuffer) {
                    pixelBufferAdaptor.append(
                        dstBuffer, withPresentationTime: sampleBuffer.presentationTimeStamp)
                    return
                }
            }
        }

        videoInput.append(sampleBuffer)
    }
}

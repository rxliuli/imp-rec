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

    func startRecording(with filter: SCContentFilter) async {
        guard !isRecording else { return }

        // On macOS 15.2+, single-window capture via desktopIndependentWindow causes
        // WindowServer to composite translucent Liquid Glass / backdrop-blur layers
        // (e.g. Chrome GlassFrame vertical tabs) without a real desktop backdrop,
        // producing flickering color bands. Capture via display-level filter + sourceRect
        // instead so WindowServer composites normally, falling back to the picker filter
        // if display-level capture is unavailable (e.g. TCC permission declined).
        if #available(macOS 15.2, *),
            let cropped = await makeDisplayCroppedCapture(for: filter)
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
                    "Started display-cropped capture \(cropped.width)x\(cropped.height) sourceRect=(\(cropped.config.sourceRect.origin.x),\(cropped.config.sourceRect.origin.y),\(cropped.config.sourceRect.width),\(cropped.config.sourceRect.height)) excluded=\(cropped.excludedCount) cornerRemaps=\(cropped.cornerMask?.remaps.count ?? 0)"
                )
                startWindowTracking(
                    windowID: cropped.windowID,
                    displayFrame: cropped.displayFrame,
                    baseConfig: cropped.config
                )
                return
            } catch {
                logger.warning(
                    "Display-cropped capture failed, falling back to window filter: \(error.localizedDescription, privacy: .public)"
                )
                cleanup(removeOutputFile: true)
            }
        }

        do {
            let (width, height) = resolveDimensions(for: filter)
            let config = makeBaseConfiguration(width: width, height: height)
            let isNonDisplay = filter.style != .display
            let streamCornerMaskScale: CGFloat? =
                isNonDisplay
                ? CGFloat(filter.pointPixelScale > 0 ? filter.pointPixelScale : 2)
                : nil
            if isNonDisplay {
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.ignoreShadowsSingleWindow = true
                config.shouldBeOpaque = false
            }
            try await startStream(
                filter: filter,
                config: config,
                width: width,
                height: height,
                streamCornerMaskScale: streamCornerMaskScale
            )
            logger.notice(
                "Started picker-filter capture \(width)x\(height) style=\(filter.style.rawValue) autoCornerMask=\(isNonDisplay)"
            )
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

    @available(macOS 15.2, *)
    private func makeDisplayCroppedCapture(
        for pickerFilter: SCContentFilter
    ) async -> DisplayCroppedCapture? {
        guard pickerFilter.style == .window,
            let targetWindow = pickerFilter.includedWindows.first
        else { return nil }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)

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
                ? displayFilter.pointPixelScale : pickerFilter.pointPixelScale
            let scale = CGFloat(rawScale > 0 ? rawScale : 2)

            let width = max(2, Int((visibleFrame.width * scale).rounded()) & ~1)
            let height = max(2, Int((visibleFrame.height * scale).rounded()) & ~1)

            // Snap sourceRect size to exact even pixel dimensions to avoid fractional resampling
            let snappedW = min(display.frame.width, CGFloat(width) / scale)
            let snappedH = min(display.frame.height, CGFloat(height) / scale)
            let localX = min(
                max(0, visibleFrame.origin.x - display.frame.origin.x),
                max(0, display.frame.width - snappedW)
            )
            let localY = min(
                max(0, visibleFrame.origin.y - display.frame.origin.y),
                max(0, display.frame.height - snappedH)
            )

            let config = makeBaseConfiguration(width: width, height: height)
            config.sourceRect = CGRect(x: localX, y: localY, width: snappedW, height: snappedH)

            let capturedRect = CGRect(
                x: display.frame.origin.x + localX,
                y: display.frame.origin.y + localY,
                width: snappedW,
                height: snappedH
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
        } catch {
            logger.warning(
                "Display-cropped capture unavailable, falling back to window filter: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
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

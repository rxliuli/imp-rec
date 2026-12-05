import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Precomputed per-pixel remapping that fills the four rounded-corner gaps of a
/// single-window capture using each frame's own interior edge pixels.
///
/// Works for both capture paths:
/// - **Display-cropped mode**: extracts the corner silhouette once from a
///   `desktopIndependentWindow` snapshot so Liquid Glass rendering remains flicker-free
///   while wallpaper/background leaks in the four corners are eliminated.
/// - **Picker-filter mode** (e.g. macOS 14–15.1 or sandboxed sessions without global
///   Screen Recording TCC permission): extracts the corner silhouette directly from the
///   first `32BGRA` stream frame's alpha channel, eliminating the black corners H.264
///   otherwise produces when dropping transparency (especially visible in Light Mode).
///
/// At recording time, each incoming `BGRA` frame copies only the masked corner pixels
/// from nearby interior pixels of the same frame, automatically adapting to Light/Dark
/// mode, window focus, scrolling, and theme changes without mutating ScreenCaptureKit's
/// backing surface.
struct WindowCornerMask: Sendable {
    struct PixelRemap: Sendable, Equatable {
        let dstRow: Int
        let dstCol: Int
        let srcRow: Int
        let srcCol: Int
    }

    let width: Int
    let height: Int
    let remaps: [PixelRemap]

    var isEmpty: Bool { remaps.isEmpty }

    /// Captures a single `desktopIndependentWindow` frame to extract the window's exact
    /// rounded-corner silhouette aligned with `capturedRect` (in global display coordinates).
    @available(macOS 14.0, *)
    static func capture(
        for window: SCWindow,
        capturedRect: CGRect,
        outputWidth: Int,
        outputHeight: Int,
        scale: CGFloat
    ) async -> WindowCornerMask? {
        let windowFrame = window.frame
        let fullWidth = Int((windowFrame.width * scale).rounded())
        let fullHeight = Int((windowFrame.height * scale).rounded())
        guard fullWidth >= 2, fullHeight >= 2 else { return nil }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = fullWidth
        config.height = fullHeight
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false

        guard
            let image = try? await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config)
        else {
            return nil
        }

        // Map `capturedRect` into pixel coordinates of `image` (top-left origin).
        let scaleX = CGFloat(image.width) / max(1, windowFrame.width)
        let scaleY = CGFloat(image.height) / max(1, windowFrame.height)
        let cropOriginX = Int(((capturedRect.origin.x - windowFrame.origin.x) * scaleX).rounded())
        let cropOriginY = Int(((capturedRect.origin.y - windowFrame.origin.y) * scaleY).rounded())

        let mask = build(
            from: image,
            cropOriginX: cropOriginX,
            cropOriginY: cropOriginY,
            outputWidth: outputWidth,
            outputHeight: outputHeight,
            scale: scale
        )
        return mask.isEmpty ? nil : mask
    }

    /// Builds a corner-fill remap table directly from a `32BGRA` stream `CVPixelBuffer`'s
    /// alpha channel (used in single-window picker-filter mode without extra permissions).
    static func build(
        from pixelBuffer: CVPixelBuffer,
        scale: CGFloat
    ) -> WindowCornerMask {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard
            CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
            width >= 4, height >= 4
        else {
            return WindowCornerMask(width: width, height: height, remaps: [])
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let rawBase = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return WindowCornerMask(width: width, height: height, remaps: [])
        }
        let base = rawBase.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        return buildFromCorners(
            outputWidth: width,
            outputHeight: height,
            scale: scale
        ) { originX, originY, boxSize in
            var alpha = [UInt8](repeating: 255, count: boxSize * boxSize)
            for y in 0..<boxSize {
                let row = originY + y
                guard row >= 0, row < height else { continue }
                let rowOffset = row * bytesPerRow
                for x in 0..<boxSize {
                    let col = originX + x
                    guard col >= 0, col < width else { continue }
                    alpha[y * boxSize + x] = base[rowOffset + col * 4 + 3]
                }
            }
            return alpha
        }
    }

    /// Builds a corner-fill remap table from an alpha-bearing window `CGImage`.
    ///
    /// Only the four small corner subregions (up to 48 pt per side) are rasterized from
    /// `image` to keep startup memory minimal even on 5K/6K displays.
    static func build(
        from image: CGImage,
        cropOriginX: Int,
        cropOriginY: Int,
        outputWidth: Int,
        outputHeight: Int,
        scale: CGFloat
    ) -> WindowCornerMask {
        buildFromCorners(
            outputWidth: outputWidth,
            outputHeight: outputHeight,
            scale: scale
        ) { localOriginX, localOriginY, boxSize in
            extractAlphaGrid(
                from: image,
                originX: cropOriginX + localOriginX,
                originY: cropOriginY + localOriginY,
                width: boxSize,
                height: boxSize
            )
        }
    }

    /// Copies `source` into `destination` (`32BGRA`) and fills the masked corner gaps.
    /// Returns `false` if dimensions or pixel format do not match.
    func apply(from source: CVPixelBuffer, to destination: CVPixelBuffer) -> Bool {
        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        let dstW = CVPixelBufferGetWidth(destination)
        let dstH = CVPixelBufferGetHeight(destination)

        guard
            srcW == width, srcH == height,
            dstW == width, dstH == height,
            CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
            CVPixelBufferGetPixelFormatType(destination) == kCVPixelFormatType_32BGRA
        else {
            return false
        }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }

        guard
            let srcBase = CVPixelBufferGetBaseAddress(source),
            let dstBase = CVPixelBufferGetBaseAddress(destination)
        else {
            return false
        }

        let srcBPR = CVPixelBufferGetBytesPerRow(source)
        let dstBPR = CVPixelBufferGetBytesPerRow(destination)

        if srcBPR == dstBPR {
            memcpy(dstBase, srcBase, srcBPR * height)
        } else {
            let rowBytes = min(width * 4, min(srcBPR, dstBPR))
            for y in 0..<height {
                memcpy(
                    dstBase.advanced(by: y * dstBPR),
                    srcBase.advanced(by: y * srcBPR),
                    rowBytes
                )
            }
        }

        for remap in remaps {
            let srcPixel = srcBase.advanced(by: remap.srcRow * srcBPR + remap.srcCol * 4)
                .load(as: UInt32.self)
            dstBase.advanced(by: remap.dstRow * dstBPR + remap.dstCol * 4)
                .storeBytes(of: srcPixel, as: UInt32.self)
        }

        return true
    }

    // MARK: - Private

    private static func buildFromCorners(
        outputWidth: Int,
        outputHeight: Int,
        scale: CGFloat,
        alphaProvider: (_ originX: Int, _ originY: Int, _ boxSize: Int) -> [UInt8]?
    ) -> WindowCornerMask {
        guard outputWidth >= 4, outputHeight >= 4 else {
            return WindowCornerMask(width: outputWidth, height: outputHeight, remaps: [])
        }

        let maxRadius = min(
            Int(ceil(48.0 * max(1.0, scale))),
            min(outputWidth / 2, outputHeight / 2) - 1
        )
        guard maxRadius >= 2 else {
            return WindowCornerMask(width: outputWidth, height: outputHeight, remaps: [])
        }

        // Skip past anti-aliased fringe and macOS 1-2 pt inner Liquid Glass bevel highlights.
        let insetPx = max(2, Int(ceil(2.5 * max(1.0, scale))))
        let boxSize = min(maxRadius + 1, min(outputWidth, outputHeight))

        let corners: [(sx: Int, sy: Int, dx: Int, dy: Int, originX: Int, originY: Int)] = [
            // Top-left
            (0, 0, 1, 1, 0, 0),
            // Top-right
            (outputWidth - 1, 0, -1, 1, outputWidth - boxSize, 0),
            // Bottom-left
            (0, outputHeight - 1, 1, -1, 0, outputHeight - boxSize),
            // Bottom-right
            (outputWidth - 1, outputHeight - 1, -1, -1, outputWidth - boxSize, outputHeight - boxSize),
        ]

        var allRemaps: [PixelRemap] = []

        for corner in corners {
            guard let alphaGrid = alphaProvider(corner.originX, corner.originY, boxSize) else {
                continue
            }

            // Convert from local corner distance (lx, ly) measured inward from the outer tip
            // into coordinates inside `alphaGrid`.
            func gridIndex(lx: Int, ly: Int) -> Int {
                let gx = corner.dx > 0 ? lx : (boxSize - 1 - lx)
                let gy = corner.dy > 0 ? ly : (boxSize - 1 - ly)
                return gy * boxSize + gx
            }

            let outerIdx = boxSize - 1
            let horizEdgeA = alphaGrid[gridIndex(lx: outerIdx, ly: 0)]
            let vertEdgeA = alphaGrid[gridIndex(lx: 0, ly: outerIdx)]
            let interiorA = alphaGrid[gridIndex(lx: outerIdx, ly: outerIdx)]
            let baseline = min(horizEdgeA, min(vertEdgeA, interiorA))
            let startA = alphaGrid[gridIndex(lx: 0, ly: 0)]

            // Skip square or clipped corners where the outer corner pixel is already opaque
            // (or matches a translucent window's normal edge opacity).
            guard baseline >= 16, Int(startA) < Int(baseline) - 4 else {
                continue
            }

            // For opaque window borders (`255`), include every sub-opaque anti-aliased pixel.
            // For translucent glass edges (e.g. Chrome Liquid Glass tabs around 235-251 with
            // +/-1 alpha jitter), leave a 2-level margin so flood-fill stops cleanly at the curve.
            let threshold = baseline == 255 ? 254 : Int(baseline) - 2

            var isOutside = [Bool](repeating: false, count: boxSize * boxSize)
            var queue: [(Int, Int)] = [(0, 0)]
            isOutside[0] = true
            var head = 0

            while head < queue.count {
                let (lx, ly) = queue[head]
                head += 1

                for (nlx, nly) in [(lx + 1, ly), (lx - 1, ly), (lx, ly + 1), (lx, ly - 1)] {
                    guard nlx >= 0, nlx < boxSize, nly >= 0, nly < boxSize else { continue }
                    let flat = nly * boxSize + nlx
                    if isOutside[flat] { continue }
                    if Int(alphaGrid[gridIndex(lx: nlx, ly: nly)]) <= threshold {
                        isOutside[flat] = true
                        queue.append((nlx, nly))
                    }
                }
            }

            let clampedInset = min(insetPx, max(0, boxSize - 1))

            for (lx, ly) in queue {
                var bestDist = Int.max
                var srcLX = clampedInset
                var srcLY = clampedInset

                // Horizontal ray inward
                var tx = lx + 1
                while tx < boxSize {
                    if !isOutside[ly * boxSize + tx] {
                        let d = tx - lx
                        if d < bestDist {
                            bestDist = d
                            srcLX = min(boxSize - 1, tx + clampedInset)
                            srcLY = max(clampedInset, ly)
                        }
                        break
                    }
                    tx += 1
                }

                // Vertical ray inward
                var ty = ly + 1
                while ty < boxSize {
                    if !isOutside[ty * boxSize + lx] {
                        let d = ty - ly
                        if d < bestDist {
                            bestDist = d
                            srcLX = max(clampedInset, lx)
                            srcLY = min(boxSize - 1, ty + clampedInset)
                        }
                        break
                    }
                    ty += 1
                }

                // Diagonal ray inward
                var step = 1
                while lx + step < boxSize && ly + step < boxSize {
                    if !isOutside[(ly + step) * boxSize + (lx + step)] {
                        let d = Int((Double(step) * 1.41421356).rounded())
                        if d < bestDist {
                            bestDist = d
                            srcLX = min(boxSize - 1, lx + step + clampedInset)
                            srcLY = min(boxSize - 1, ly + step + clampedInset)
                        }
                        break
                    }
                    step += 1
                }

                // Guarantee the chosen source pixel lies inside the window.
                while isOutside[srcLY * boxSize + srcLX]
                    && (srcLX < boxSize - 1 || srcLY < boxSize - 1)
                {
                    srcLX = min(boxSize - 1, srcLX + 1)
                    srcLY = min(boxSize - 1, srcLY + 1)
                }

                guard !isOutside[srcLY * boxSize + srcLX] else { continue }

                let dstCol = corner.sx + corner.dx * lx
                let dstRow = corner.sy + corner.dy * ly
                let srcCol = corner.sx + corner.dx * srcLX
                let srcRow = corner.sy + corner.dy * srcLY

                guard
                    dstCol >= 0, dstCol < outputWidth, dstRow >= 0, dstRow < outputHeight,
                    srcCol >= 0, srcCol < outputWidth, srcRow >= 0, srcRow < outputHeight
                else {
                    continue
                }

                allRemaps.append(
                    PixelRemap(dstRow: dstRow, dstCol: dstCol, srcRow: srcRow, srcCol: srcCol))
            }
        }

        return WindowCornerMask(width: outputWidth, height: outputHeight, remaps: allRemaps)
    }

    /// Extracts the alpha plane for the requested pixel rect in `image` (top-left origin).
    /// Pixels outside `image` bounds default to opaque (`255`) so clipped edges are not masked.
    private static func extractAlphaGrid(
        from image: CGImage,
        originX: Int,
        originY: Int,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        let imgRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let reqRect = CGRect(x: originX, y: originY, width: width, height: height)
        let clipped = imgRect.intersection(reqRect)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
            return nil
        }

        guard let cropped = image.cropping(to: clipped) else {
            return nil
        }

        let cw = cropped.width
        let ch = cropped.height
        var rgba = [UInt8](repeating: 0, count: cw * ch * 4)
        guard
            let ctx = CGContext(
                data: &rgba,
                width: cw,
                height: ch,
                bitsPerComponent: 8,
                bytesPerRow: cw * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else {
            return nil
        }

        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cw, height: ch))

        if cw == width && ch == height && Int(clipped.origin.x) == originX
            && Int(clipped.origin.y) == originY
        {
            var alpha = [UInt8](repeating: 255, count: width * height)
            for i in 0..<(width * height) {
                alpha[i] = rgba[i * 4 + 3]
            }
            return alpha
        }

        var alpha = [UInt8](repeating: 255, count: width * height)
        let dx = Int(clipped.origin.x) - originX
        let dy = Int(clipped.origin.y) - originY
        for y in 0..<ch {
            for x in 0..<cw {
                let dstX = dx + x
                let dstY = dy + y
                if dstX >= 0 && dstX < width && dstY >= 0 && dstY < height {
                    alpha[dstY * width + dstX] = rgba[(y * cw + x) * 4 + 3]
                }
            }
        }
        return alpha
    }
}

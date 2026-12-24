//
//  BlackBarDetector.swift
//  VideoPaper
//

import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia

struct BlackBarDetector: Sendable {
    private static let sampleCount = 7
    private static let analysisMaxDimension: CGFloat = 320
    /// 8-bit luma threshold (0-255) above which a pixel is considered non-black content.
    private static let nonBlackLumaThreshold: UInt8 = 20
    /// Minimum fraction of non-black pixels in a row/column to treat that line as active content.
    private static let activeLinePixelFraction: Double = 0.02
    /// Minimum bar thickness on an edge (as a fraction of dimension) before cropping that edge.
    private static let minimumEdgeBarFraction: Double = 0.03
    /// Small inward safety margin on cropped edges to remove 1-2px anti-aliased fringe.
    private static let edgeSafetyInsetFraction: Double = 0.004
    /// Minimum remaining active fraction in either dimension (guards against dark/abstract videos).
    private static let minimumActiveDimensionFraction: Double = 0.40
    /// Skip nearly all-black frames (e.g. fades) so they don't skew bounds.
    private static let minimumFrameAverageLuma: Double = 0.03

    /// Samples frames across `url` (optionally within `timeRange`) and returns an even-pixel
    /// crop rectangle in oriented top-left video coordinates, or `nil` if no meaningful black bars exist.
    @concurrent
    static func detect(url: URL, timeRange: CMTimeRange? = nil) async -> CGRect? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let rawDuration = try? await asset.load(.duration),
              let naturalSize = try? await track.load(.naturalSize),
              let preferredTransform = try? await track.load(.preferredTransform) else {
            return nil
        }

        let totalSeconds = CMTimeGetSeconds(rawDuration)
        guard totalSeconds.isFinite, totalSeconds > 0 else { return nil }

        let orientedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let sourceWidth = Int(abs(orientedRect.width).rounded())
        let sourceHeight = Int(abs(orientedRect.height).rounded())
        guard sourceWidth >= 32, sourceHeight >= 32 else { return nil }

        let windowStart: Double
        let windowEnd: Double
        if let timeRange {
            let s = max(0, CMTimeGetSeconds(timeRange.start))
            let d = max(0, CMTimeGetSeconds(timeRange.duration))
            windowStart = min(s, totalSeconds)
            windowEnd = min(s + d, totalSeconds)
        } else {
            windowStart = 0
            windowEnd = totalSeconds
        }
        let span = windowEnd - windowStart
        guard span > 0.1 else { return nil }

        // Avoid the outermost 5% when possible so fades don't waste samples.
        let pad = span > 2.0 ? span * 0.05 : 0
        let sampleStart = windowStart + pad
        let sampleEnd = max(sampleStart, windowEnd - pad)
        let sampleSpan = sampleEnd - sampleStart

        let times: [CMTime] = (0..<sampleCount).map { idx in
            let fraction = sampleCount > 1 ? Double(idx) / Double(sampleCount - 1) : 0.5
            let t = sampleStart + sampleSpan * fraction
            return CMTime(seconds: t, preferredTimescale: 600)
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: analysisMaxDimension, height: analysisMaxDimension)
        let tol = CMTime(seconds: min(0.5, span / 12.0), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        var images: [CGImage] = []
        images.reserveCapacity(sampleCount)

        do {
            try await withTaskCancellationHandler {
                for await result in generator.images(for: times) {
                    try Task.checkCancellation()
                    if case .success(_, let image, _) = result {
                        images.append(image)
                    }
                }
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
        } catch {
            return nil
        }

        guard let normalized = detectNormalizedCropRect(from: images) else {
            return nil
        }
        return pixelCropRect(normalized: normalized, width: sourceWidth, height: sourceHeight)
    }

    /// Detects static black bars across a set of sampled frames by taking the union of active
    /// content bounds across all non-black frames. Returns a normalized top-left `CGRect` in
    /// `[0, 1] x [0, 1]`, or `nil` if no edge has a meaningful black bar.
    static func detectNormalizedCropRect(from images: [CGImage]) -> CGRect? {
        guard !images.isEmpty else { return nil }

        var unionMinX = 1.0
        var unionMaxX = 0.0
        var unionMinY = 1.0
        var unionMaxY = 0.0
        var validFrames = 0

        for image in images {
            guard let bounds = activeNormalizedBounds(of: image) else { continue }
            validFrames += 1
            unionMinX = min(unionMinX, bounds.minX)
            unionMaxX = max(unionMaxX, bounds.maxX)
            unionMinY = min(unionMinY, bounds.minY)
            unionMaxY = max(unionMaxY, bounds.maxY)
        }

        guard validFrames > 0, unionMaxX > unionMinX, unionMaxY > unionMinY else {
            return nil
        }

        let leftBar = unionMinX
        let rightBar = 1.0 - unionMaxX
        let topBar = unionMinY
        let bottomBar = 1.0 - unionMaxY

        let hasLeft = leftBar >= minimumEdgeBarFraction
        let hasRight = rightBar >= minimumEdgeBarFraction
        let hasTop = topBar >= minimumEdgeBarFraction
        let hasBottom = bottomBar >= minimumEdgeBarFraction

        guard hasLeft || hasRight || hasTop || hasBottom else {
            return nil
        }

        let finalMinX = hasLeft ? min(1.0, unionMinX + edgeSafetyInsetFraction) : 0.0
        let finalMaxX = hasRight ? max(0.0, unionMaxX - edgeSafetyInsetFraction) : 1.0
        let finalMinY = hasTop ? min(1.0, unionMinY + edgeSafetyInsetFraction) : 0.0
        let finalMaxY = hasBottom ? max(0.0, unionMaxY - edgeSafetyInsetFraction) : 1.0

        let finalW = finalMaxX - finalMinX
        let finalH = finalMaxY - finalMinY
        guard finalW >= minimumActiveDimensionFraction,
              finalH >= minimumActiveDimensionFraction else {
            return nil
        }

        return CGRect(x: finalMinX, y: finalMinY, width: finalW, height: finalH)
    }

    /// Maps a normalized `[0, 1]` crop rectangle to even pixel coordinates within `(width, height)`.
    static func pixelCropRect(normalized: CGRect, width: Int, height: Int) -> CGRect? {
        guard width >= 32, height >= 32 else { return nil }

        let rawX = max(0, min(width - 2, Int((normalized.minX * Double(width)).rounded(.up))))
        let rawY = max(0, min(height - 2, Int((normalized.minY * Double(height)).rounded(.up))))
        let rawMaxX = max(rawX + 2, min(width, Int((normalized.maxX * Double(width)).rounded(.down))))
        let rawMaxY = max(rawY + 2, min(height, Int((normalized.maxY * Double(height)).rounded(.down))))

        // Snap to even pixel boundaries for 4:2:0 HEVC.
        let evenX = rawX + (rawX % 2)
        let evenY = rawY + (rawY % 2)
        var evenW = (rawMaxX - evenX) - ((rawMaxX - evenX) % 2)
        var evenH = (rawMaxY - evenY) - ((rawMaxY - evenY) % 2)

        evenW = min(evenW, width - evenX)
        evenH = min(evenH, height - evenY)
        evenW -= evenW % 2
        evenH -= evenH % 2

        guard evenW >= 16, evenH >= 16 else { return nil }
        if evenX == 0 && evenY == 0 && evenW >= width - 2 && evenH >= height - 2 {
            return nil
        }

        return CGRect(x: evenX, y: evenY, width: evenW, height: evenH)
    }

    /// Scans a single frame in top-left image coordinates and returns its normalized active bounds,
    /// or `nil` if the frame is nearly all black.
    private static func activeNormalizedBounds(of image: CGImage) -> CGRect? {
        let srcW = image.width
        let srcH = image.height
        guard srcW >= 8, srcH >= 8 else { return nil }

        let scale = min(1.0, analysisMaxDimension / CGFloat(max(srcW, srcH)))
        let w = max(8, Int((CGFloat(srcW) * scale).rounded()))
        let h = max(8, Int((CGFloat(srcH) * scale).rounded()))

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Note: In a CGContext bitmap backed by a top-down byte buffer, row 0 in memory
        // corresponds to the TOP of the drawn CGImage.
        var totalLuma = 0.0
        var colActiveCount = [Int](repeating: 0, count: w)
        var rowActiveCount = [Int](repeating: 0, count: h)

        for y in 0..<h {
            let rowOffset = y * w * 4
            var rowHits = 0
            for x in 0..<w {
                let i = rowOffset + x * 4
                let r = Double(rgba[i])
                let g = Double(rgba[i + 1])
                let b = Double(rgba[i + 2])
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                totalLuma += luma
                if luma >= Double(nonBlackLumaThreshold) {
                    rowHits += 1
                    colActiveCount[x] += 1
                }
            }
            rowActiveCount[y] = rowHits
        }

        let avgLuma = totalLuma / (Double(w * h) * 255.0)
        guard avgLuma >= minimumFrameAverageLuma else {
            return nil
        }

        let minColHits = max(1, Int((Double(h) * activeLinePixelFraction).rounded(.up)))
        let minRowHits = max(1, Int((Double(w) * activeLinePixelFraction).rounded(.up)))

        guard let minX = (0..<w).first(where: { colActiveCount[$0] >= minColHits }),
              let maxX = (0..<w).reversed().first(where: { colActiveCount[$0] >= minColHits }),
              let minY = (0..<h).first(where: { rowActiveCount[$0] >= minRowHits }),
              let maxY = (0..<h).reversed().first(where: { rowActiveCount[$0] >= minRowHits }) else {
            return nil
        }

        return CGRect(
            x: Double(minX) / Double(w),
            y: Double(minY) / Double(h),
            width: Double(maxX - minX + 1) / Double(w),
            height: Double(maxY - minY + 1) / Double(h)
        )
    }
}

//
//  ThumbnailService.swift
//  VideoPaper
//

import Foundation
import AVFoundation
import AppKit
import CoreMedia

struct ThumbnailService: Sendable {
    /// Samples [10%, 25%, 50%] of the video with bounded keyframe tolerance and returns PNG data
    /// for the brightest frame so clips with dark/black fade-ins produce a clear thumbnail.
    @concurrent
    static func generatePNGData(for videoURL: URL) async throws -> Data {
        let asset = AVURLAsset(url: videoURL)
        let duration = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(duration)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1200, height: 1200)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        let candidateTimes: [CMTime]
        if durationSeconds.isFinite && durationSeconds > 0.2 {
            let fractions = [0.10, 0.25, 0.50]
            candidateTimes = fractions.map { f in
                let sec = max(0, min(durationSeconds - 0.05, durationSeconds * f))
                return CMTime(seconds: sec, preferredTimescale: 600)
            }
        } else {
            candidateTimes = [.zero]
        }

        var bestImage: CGImage?
        var bestLuma: Double = -1

        for time in candidateTimes {
            if let (cgImage, _) = try? await generator.image(at: time) {
                let luma = averageLuma(of: cgImage)
                if luma > bestLuma {
                    bestLuma = luma
                    bestImage = cgImage
                }
            }
        }

        if let bestImage {
            return try pngData(from: bestImage)
        }

        // Fallback to first available frame if all bounded samples failed
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let (fallbackImage, _) = try await generator.image(at: .zero)
        return try pngData(from: fallbackImage)
    }

    @concurrent
    static func convertImageToPNGData(from imageURL: URL) async throws -> Data {
        guard let nsImage = NSImage(contentsOf: imageURL),
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw ThumbnailGenerationError.failedToConvertError
        }
        return try pngData(from: cgImage)
    }

    private static func averageLuma(of cgImage: CGImage) -> Double {
        let sampleW = 32
        let sampleH = 18
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var sum: Double = 0
        let count = sampleW * sampleH
        for i in 0..<count {
            let r = Double(pixels[i * 4])
            let g = Double(pixels[i * 4 + 1])
            let b = Double(pixels[i * 4 + 2])
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return sum / Double(count)
    }

    private static func pngData(from cgImage: CGImage) throws -> Data {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw ThumbnailGenerationError.failedToConvertError
        }
        return data
    }
}

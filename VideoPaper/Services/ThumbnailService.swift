//
//  ThumbnailService.swift
//  VideoPaper
//

import Foundation
import AVFoundation
import AppKit
import CoreMedia

struct ThumbnailService: Sendable {
    @concurrent
    static func generatePNGData(
        for videoURL: URL,
        at time: CMTime = CMTime(seconds: 0.5, preferredTimescale: 600)
    ) async throws -> Data {
        let asset = AVURLAsset(url: videoURL)
        let duration = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(duration)
        let targetTime: CMTime
        if durationSeconds.isFinite && durationSeconds > 0 {
            let clamped = min(CMTimeGetSeconds(time), max(0, durationSeconds * 0.25))
            targetTime = CMTime(seconds: clamped, preferredTimescale: 600)
        } else {
            targetTime = .zero
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1200, height: 1200)

        let (cgImage, _) = try await generator.image(at: targetTime)
        return try pngData(from: cgImage)
    }

    @concurrent
    static func convertImageToPNGData(from imageURL: URL) async throws -> Data {
        guard let nsImage = NSImage(contentsOf: imageURL),
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw ThumbnailGenerationError.failedToConvertError
        }
        return try pngData(from: cgImage)
    }

    private static func pngData(from cgImage: CGImage) throws -> Data {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw ThumbnailGenerationError.failedToConvertError
        }
        return data
    }
}

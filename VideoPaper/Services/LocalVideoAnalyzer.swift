//
//  LocalVideoAnalyzer.swift
//  VideoPaper
//

import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia

struct LocalVideoAnalysis: Sendable {
    let filmstripFrames: [CGImage]
    let recommendation: TrimSelection
    let hasDarkEdges: Bool
}

struct LocalVideoAnalyzer: Sendable {
    private static let totalSamples = 20
    private static let filmstripCount = 12

    @concurrent
    static func analyze(url: URL) async throws -> LocalVideoAnalysis {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(duration)
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            return LocalVideoAnalysis(
                filmstripFrames: [],
                recommendation: TrimSelection(startSeconds: 0, endSeconds: 0, reason: nil),
                hasDarkEdges: false
            )
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 135)
        let tol = CMTime(seconds: min(0.5, durationSeconds / 40.0), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        let sampleCount = max(2, min(totalSamples, Int((durationSeconds * 2).rounded())))
        let times: [CMTime] = (0..<sampleCount).map { idx in
            let fraction = Double(idx) / Double(max(1, sampleCount - 1))
            let sec = min(max(0, durationSeconds - 0.05), durationSeconds * fraction)
            return CMTime(seconds: sec, preferredTimescale: 600)
        }

        var decodedFrames: [(time: Double, image: CGImage, luma: Double)] = []
        decodedFrames.reserveCapacity(sampleCount)

        try await withTaskCancellationHandler {
            for await result in generator.images(for: times) {
                try Task.checkCancellation()
                if case .success(let requestedTime, let cgImage, let actualTime) = result {
                    let sec = CMTimeGetSeconds(actualTime).isFinite ? CMTimeGetSeconds(actualTime) : CMTimeGetSeconds(requestedTime)
                    let luma = ThumbnailService.averageLuma(of: cgImage)
                    decodedFrames.append((time: max(0, sec), image: cgImage, luma: luma))
                }
            }
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }

        decodedFrames.sort { $0.time < $1.time }
        var lumaSamples = decodedFrames.map { (time: $0.time, luma: $0.luma) }

        // 3-step binary refinement on leading/trailing dark transitions so long clips with
        // short active footage (e.g. 25s scene + 2m51s black tail) land within ~1s of the true edge.
        if let firstBright = lumaSamples.firstIndex(where: { $0.luma >= SmartTrimRecommender.darkLumaThreshold }),
           firstBright > 0 {
            let refined = await refineBoundary(
                generator: generator,
                darkTime: lumaSamples[firstBright - 1].time,
                brightTime: lumaSamples[firstBright].time
            )
            lumaSamples.append(refined)
        }
        if let lastBright = lumaSamples.lastIndex(where: { $0.luma >= SmartTrimRecommender.darkLumaThreshold }),
           lastBright < lumaSamples.count - 1 {
            let refined = await refineBoundary(
                generator: generator,
                darkTime: lumaSamples[lastBright + 1].time,
                brightTime: lumaSamples[lastBright].time
            )
            lumaSamples.append(refined)
        }

        let (recommendation, hasDarkEdges) = SmartTrimRecommender.recommendFromLumaSamples(
            lumaSamples,
            duration: durationSeconds
        )

        let filmstrip = YouTubeStoryboardLoader.downsample(decodedFrames.map(\.image), maxCount: filmstripCount)
        return LocalVideoAnalysis(
            filmstripFrames: filmstrip,
            recommendation: recommendation,
            hasDarkEdges: hasDarkEdges
        )
    }

    private static func refineBoundary(
        generator: AVAssetImageGenerator,
        darkTime: Double,
        brightTime: Double
    ) async -> (time: Double, luma: Double) {
        var lo = darkTime
        var hi = brightTime
        var bestBright = (time: brightTime, luma: SmartTrimRecommender.darkLumaThreshold)

        for _ in 0..<3 {
            if Task.isCancelled { break }
            let mid = (lo + hi) / 2.0
            let cm = CMTime(seconds: mid, preferredTimescale: 600)
            if let (img, _) = try? await generator.image(at: cm) {
                let luma = ThumbnailService.averageLuma(of: img)
                if luma >= SmartTrimRecommender.darkLumaThreshold {
                    hi = mid
                    bestBright = (time: mid, luma: luma)
                } else {
                    lo = mid
                }
            } else {
                break
            }
        }
        return bestBright
    }
}

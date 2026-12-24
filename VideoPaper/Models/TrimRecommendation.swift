//
//  TrimRecommendation.swift
//  VideoPaper
//

import Foundation
import CoreGraphics
import CoreMedia

struct HeatmapPoint: Sendable, Equatable {
    let startTime: Double
    let endTime: Double
    let value: Double
}

struct StoryboardFragment: Sendable, Equatable {
    let url: URL
    let startTime: Double
    let duration: Double
}

struct StoryboardSpec: Sendable, Equatable {
    let width: Int
    let height: Int
    let rows: Int
    let columns: Int
    let fps: Double
    let fragments: [StoryboardFragment]
}

struct TimedFrame: Sendable {
    let time: Double
    let image: CGImage
}

struct TrimSelection: Sendable, Equatable {
    let startSeconds: Double
    let endSeconds: Double
    let reason: String?

    var durationSeconds: Double {
        max(0, endSeconds - startSeconds)
    }

    /// Canonical converter to `CMTimeRange?`. Returns `nil` when selection covers the full video
    /// within a small floating-point epsilon (`0.1s`) so zero-re-encode fast paths are preserved.
    func cmTimeRange(totalDuration: Double) -> CMTimeRange? {
        guard totalDuration.isFinite, totalDuration > 0 else { return nil }
        let clampedStart = max(0, min(startSeconds, totalDuration))
        let clampedEnd = max(clampedStart, min(endSeconds, totalDuration))
        if clampedStart <= 0.1 && (totalDuration - clampedEnd) <= 0.1 {
            return nil
        }
        guard clampedEnd - clampedStart >= 0.5 else { return nil }
        return CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 600),
            duration: CMTime(seconds: clampedEnd - clampedStart, preferredTimescale: 600)
        )
    }
}

enum SmartTrimRecommender {
    static let defaultTargetLength: Double = 20.0
    static let darkLumaThreshold: Double = 12.0

    /// Recommends a ~20s wallpaper segment from YouTube's "Most Replayed" heatmap data.
    /// Avoids the first and last 5% on videos longer than 60s to skip intros and end-screen credits.
    static func recommendFromHeatmap(
        _ points: [HeatmapPoint],
        duration: Double,
        targetLength: Double = defaultTargetLength
    ) -> TrimSelection {
        guard duration.isFinite, duration > 0 else {
            return TrimSelection(startSeconds: 0, endSeconds: 0, reason: nil)
        }

        // Short videos don't need trimming
        if duration <= targetLength + 5.0 {
            return TrimSelection(startSeconds: 0, endSeconds: duration, reason: "Full clip")
        }

        let minStart = duration > 60.0 ? duration * 0.05 : 0.0
        let maxEnd = duration > 60.0 ? duration * 0.95 : duration
        let effectiveTarget = min(targetLength, max(1.0, maxEnd - minStart))

        // Clamp and sort valid heatmap points
        let validPoints = points
            .filter { $0.startTime.isFinite && $0.endTime.isFinite && $0.value.isFinite && $0.endTime > $0.startTime }
            .map { pt in
                HeatmapPoint(
                    startTime: max(0, min(pt.startTime, duration)),
                    endTime: max(0, min(pt.endTime, duration)),
                    value: max(0, pt.value)
                )
            }
            .sorted { $0.startTime < $1.startTime }

        let maxVal = validPoints.map(\.value).max() ?? 0
        let minVal = validPoints.map(\.value).min() ?? 0
        let hasSignal = !validPoints.isEmpty && (maxVal - minVal) > 0.001

        if hasSignal {
            var bestScore: Double = -1
            var bestStart: Double = minStart
            let step = max(1.0, min(2.0, (maxEnd - minStart) / 80.0))

            var candidateStart = minStart
            while candidateStart + effectiveTarget <= maxEnd + 0.001 {
                let candidateEnd = min(maxEnd, candidateStart + effectiveTarget)
                let score = windowScore(points: validPoints, start: candidateStart, end: candidateEnd)
                if score > bestScore {
                    bestScore = score
                    bestStart = candidateStart
                }
                candidateStart += step
            }

            let snappedStart = (bestStart * 2.0).rounded() / 2.0
            let snappedEnd = min(duration, ((snappedStart + effectiveTarget) * 2.0).rounded() / 2.0)
            return TrimSelection(startSeconds: snappedStart, endSeconds: snappedEnd, reason: "Most Replayed")
        }

        // Deterministic fallback when no heatmap is available: skip opening intro
        let fallbackStart = (min(duration * 0.10, 15.0) * 2.0).rounded() / 2.0
        let fallbackEnd = min(duration, ((fallbackStart + effectiveTarget) * 2.0).rounded() / 2.0)
        return TrimSelection(startSeconds: fallbackStart, endSeconds: fallbackEnd, reason: "Recommended")
    }

    /// Recommends a clean non-black segment from local video luma samples.
    static func recommendFromLumaSamples(
        _ samples: [(time: Double, luma: Double)],
        duration: Double,
        targetLength: Double = defaultTargetLength
    ) -> (selection: TrimSelection, hasDarkEdges: Bool) {
        guard duration.isFinite, duration > 0 else {
            return (TrimSelection(startSeconds: 0, endSeconds: 0, reason: nil), false)
        }

        let sorted = samples
            .filter { $0.time.isFinite && $0.luma.isFinite }
            .sorted { $0.time < $1.time }

        guard !sorted.isEmpty else {
            return (TrimSelection(startSeconds: 0, endSeconds: duration, reason: nil), false)
        }

        let firstBrightIdx = sorted.firstIndex { $0.luma >= darkLumaThreshold }
        let lastBrightIdx = sorted.lastIndex { $0.luma >= darkLumaThreshold }

        // All-dark video (e.g. night sky) -> fall back safely to full duration
        guard let firstIdx = firstBrightIdx, let lastIdx = lastBrightIdx, firstIdx <= lastIdx else {
            return (TrimSelection(startSeconds: 0, endSeconds: duration, reason: nil), false)
        }

        let hasLeadingDark = firstIdx > 0 && sorted[0].luma < darkLumaThreshold
        let hasTrailingDark = lastIdx < sorted.count - 1 && sorted[sorted.count - 1].luma < darkLumaThreshold
        let hasDarkEdges = hasLeadingDark || hasTrailingDark

        let contentStart = hasLeadingDark ? max(0, sorted[firstIdx].time) : 0.0
        let contentEnd = hasTrailingDark ? min(duration, sorted[lastIdx].time) : duration
        let contentSpan = contentEnd - contentStart

        guard contentSpan >= 0.5 else {
            return (TrimSelection(startSeconds: 0, endSeconds: duration, reason: nil), false)
        }

        // If the active non-black footage is already concise (<= 35s), keep the whole active clip
        if contentSpan <= 35.0 {
            let reason = hasDarkEdges ? "Auto-trimmed dark edges" : "Full clip"
            return (
                TrimSelection(
                    startSeconds: (contentStart * 2.0).rounded() / 2.0,
                    endSeconds: min(duration, (contentEnd * 2.0).rounded() / 2.0),
                    reason: reason
                ),
                hasDarkEdges
            )
        }

        // Long clip: pick the brightest targetLength window inside the non-black span
        let effectiveTarget = min(targetLength, contentSpan)
        let brightSamples = Array(sorted[firstIdx...lastIdx])
        var bestScore: Double = -1
        var bestStart = contentStart

        for sample in brightSamples {
            let candidateStart = sample.time
            let candidateEnd = candidateStart + effectiveTarget
            guard candidateEnd <= contentEnd + 0.5 else { continue }
            let inWindow = brightSamples.filter { $0.time >= candidateStart && $0.time <= candidateEnd }
            guard !inWindow.isEmpty else { continue }
            let avg = inWindow.map(\.luma).reduce(0, +) / Double(inWindow.count)
            if avg > bestScore {
                bestScore = avg
                bestStart = candidateStart
            }
        }

        let snappedStart = max(contentStart, (bestStart * 2.0).rounded() / 2.0)
        let snappedEnd = min(contentEnd, ((snappedStart + effectiveTarget) * 2.0).rounded() / 2.0)
        return (
            TrimSelection(
                startSeconds: snappedStart,
                endSeconds: snappedEnd,
                reason: hasDarkEdges ? "Auto-trimmed & highlighted" : "Recommended"
            ),
            hasDarkEdges
        )
    }

    private static func windowScore(points: [HeatmapPoint], start: Double, end: Double) -> Double {
        var weightedSum: Double = 0
        for pt in points {
            let overlapStart = max(start, pt.startTime)
            let overlapEnd = min(end, pt.endTime)
            if overlapEnd > overlapStart {
                weightedSum += (overlapEnd - overlapStart) * pt.value
            }
        }
        return weightedSum
    }
}

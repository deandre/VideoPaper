//
//  YouTubeStoryboardLoader.swift
//  VideoPaper
//

import Foundation
import CoreGraphics
import ImageIO

struct StoryboardLoadResult: Sendable {
    let filmstripFrames: [CGImage]
    let scrubFrames: [TimedFrame]

    func frame(at time: Double) -> CGImage? {
        guard !scrubFrames.isEmpty else { return nil }
        if time <= scrubFrames[0].time { return scrubFrames[0].image }
        if time >= scrubFrames[scrubFrames.count - 1].time { return scrubFrames[scrubFrames.count - 1].image }

        // Binary search nearest frame
        var lo = 0
        var hi = scrubFrames.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if scrubFrames[mid].time < time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo > 0 && abs(scrubFrames[lo - 1].time - time) < abs(scrubFrames[lo].time - time) {
            return scrubFrames[lo - 1].image
        }
        return scrubFrames[lo].image
    }
}

struct YouTubeStoryboardLoader: Sendable {
    typealias DataFetcher = @Sendable (URL) async throws -> Data

    private static let maxSheetsToFetch = 6
    private static let filmstripCount = 12
    private static let maxScrubFrames = 60

    @concurrent
    static func load(
        spec: StoryboardSpec,
        totalDuration: Double,
        fetchData: DataFetcher = defaultFetchData
    ) async -> StoryboardLoadResult {
        let selectedFragments = selectFragments(spec.fragments, maxCount: maxSheetsToFetch)
        var allTimedFrames: [TimedFrame] = []

        for fragment in selectedFragments {
            if Task.isCancelled { break }
            guard let data = try? await fetchData(fragment.url),
                  let sheetImage = decodeCGImage(from: data) else {
                continue
            }
            let sliced = sliceSpriteSheet(
                sheetImage,
                spec: spec,
                fragment: fragment,
                totalDuration: totalDuration
            )
            allTimedFrames.append(contentsOf: sliced)
        }

        allTimedFrames.sort { $0.time < $1.time }

        let scrubFrames = downsample(allTimedFrames, maxCount: maxScrubFrames)
        let filmstrip = downsample(allTimedFrames, maxCount: filmstripCount).map(\.image)

        return StoryboardLoadResult(filmstripFrames: filmstrip, scrubFrames: scrubFrames)
    }

    static func selectFragments(_ fragments: [StoryboardFragment], maxCount: Int) -> [StoryboardFragment] {
        guard fragments.count > maxCount, maxCount > 0 else { return fragments }
        var picked: [StoryboardFragment] = []
        let lastIndex = fragments.count - 1
        for i in 0..<maxCount {
            let idx = Int((Double(i) * Double(lastIndex) / Double(maxCount - 1)).rounded())
            if picked.last != fragments[idx] {
                picked.append(fragments[idx])
            }
        }
        return picked
    }

    static func sliceSpriteSheet(
        _ sheet: CGImage,
        spec: StoryboardSpec,
        fragment: StoryboardFragment,
        totalDuration: Double
    ) -> [TimedFrame] {
        let maxCells = spec.rows * spec.columns
        let expectedFrames = min(maxCells, max(1, Int((fragment.duration * spec.fps).rounded())))
        let stepSeconds = fragment.duration / Double(expectedFrames)

        var frames: [TimedFrame] = []
        frames.reserveCapacity(expectedFrames)

        for idx in 0..<expectedFrames {
            let row = idx / spec.columns
            let col = idx % spec.columns
            let x = col * spec.width
            let y = row * spec.height

            // Bounds check against actual JPEG dimensions (partial final sheets may have fewer rows)
            guard x + spec.width <= sheet.width, y + spec.height <= sheet.height else {
                break
            }

            let time = fragment.startTime + (Double(idx) * stepSeconds)
            if totalDuration > 0 && time > totalDuration + 0.5 {
                break
            }

            let rect = CGRect(x: x, y: y, width: spec.width, height: spec.height)
            if let tile = sheet.cropping(to: rect) {
                frames.append(TimedFrame(time: min(time, max(0, totalDuration)), image: tile))
            }
        }
        return frames
    }

    static func downsample<T>(_ items: [T], maxCount: Int) -> [T] {
        guard items.count > maxCount, maxCount > 0 else { return items }
        if maxCount == 1 { return [items[0]] }
        var out: [T] = []
        out.reserveCapacity(maxCount)
        let lastIndex = items.count - 1
        for i in 0..<maxCount {
            let idx = Int((Double(i) * Double(lastIndex) / Double(maxCount - 1)).rounded())
            out.append(items[idx])
        }
        return out
    }

    private static func decodeCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static let defaultFetchData: DataFetcher = { url in
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

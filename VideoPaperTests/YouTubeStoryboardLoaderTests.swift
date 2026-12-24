//
//  YouTubeStoryboardLoaderTests.swift
//  VideoPaperTests
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Testing
@testable import VideoPaper

struct YouTubeStoryboardLoaderTests {
    private static func makeSyntheticSpriteSheetData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = try #require(ctx.makeImage())

        let mutableData = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))
        return mutableData as Data
    }

    @Test func slicesPartialFinalSheetAndLooksUpNearestFrameOffline() async throws {
        // 2x2 grid of 40x20 tiles (80x40 total sheet), fps = 1.0
        // Fragment 1 has duration 4s (all 4 tiles), Fragment 2 has duration 2s (only 2 tiles -> no trailing black cells)
        let jpegData = try Self.makeSyntheticSpriteSheetData(width: 80, height: 40)
        let f1 = StoryboardFragment(url: URL(string: "https://example.com/s0.jpg")!, startTime: 0, duration: 4)
        let f2 = StoryboardFragment(url: URL(string: "https://example.com/s1.jpg")!, startTime: 4, duration: 2)
        let spec = StoryboardSpec(width: 40, height: 20, rows: 2, columns: 2, fps: 1.0, fragments: [f1, f2])

        let result = await YouTubeStoryboardLoader.load(spec: spec, totalDuration: 6.0) { _ in
            jpegData
        }

        // 4 tiles from f1 + 2 tiles from f2 = 6 total scrub frames
        #expect(result.scrubFrames.count == 6)
        #expect(result.filmstripFrames.count == 6)
        #expect(result.frame(at: -1) != nil)
        #expect(result.frame(at: 3.2) != nil)
        #expect(result.frame(at: 99) != nil)
    }

    @Test func boundsSelectedFragmentsAndHandlesHTTPFailuresGracefully() async {
        let manyFragments = (0..<20).map { idx in
            StoryboardFragment(url: URL(string: "https://example.com/s\(idx).jpg")!, startTime: Double(idx * 10), duration: 10)
        }
        let picked = YouTubeStoryboardLoader.selectFragments(manyFragments, maxCount: 6)
        #expect(picked.count == 6)
        #expect(picked.first?.startTime == 0)
        #expect(picked.last?.startTime == 190)

        let spec = StoryboardSpec(width: 40, height: 20, rows: 2, columns: 2, fps: 1.0, fragments: manyFragments)
        let failed = await YouTubeStoryboardLoader.load(spec: spec, totalDuration: 200) { _ in
            throw URLError(.timedOut)
        }
        #expect(failed.filmstripFrames.isEmpty)
        #expect(failed.scrubFrames.isEmpty)
        #expect(failed.frame(at: 10) == nil)
    }
}

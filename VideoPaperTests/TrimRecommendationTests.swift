//
//  TrimRecommendationTests.swift
//  VideoPaperTests
//

import Foundation
import CoreMedia
import Testing
@testable import VideoPaper

struct TrimRecommendationTests {
    @Test func heatmapSelectsPeakWindowAvoidingIntroAndCredits() {
        // 200s video: high spike at 0..8s (excluded first 5% = 10s), true peak at 90..115s
        let points: [HeatmapPoint] = [
            HeatmapPoint(startTime: 0, endTime: 8, value: 1.0),
            HeatmapPoint(startTime: 8, endTime: 85, value: 0.2),
            HeatmapPoint(startTime: 85, endTime: 115, value: 0.95),
            HeatmapPoint(startTime: 115, endTime: 200, value: 0.1)
        ]

        let rec = SmartTrimRecommender.recommendFromHeatmap(points, duration: 200, targetLength: 20)
        #expect(rec.reason == "Most Replayed")
        #expect(rec.startSeconds >= 85 && rec.startSeconds <= 96)
        #expect(abs(rec.durationSeconds - 20.0) <= 0.5)
    }

    @Test func heatmapFallbacksHandleEmptyFlatAndShortVideos() {
        // Empty heatmap on 180s video -> skips intro (~15s) + 20s window
        let empty = SmartTrimRecommender.recommendFromHeatmap([], duration: 180, targetLength: 20)
        #expect(empty.startSeconds == 15.0)
        #expect(empty.endSeconds == 35.0)

        // Flat heatmap -> deterministic fallback
        let flat = SmartTrimRecommender.recommendFromHeatmap(
            [HeatmapPoint(startTime: 0, endTime: 120, value: 0.5)],
            duration: 120,
            targetLength: 20
        )
        #expect(flat.reason == "Recommended")
        #expect(flat.durationSeconds == 20.0)

        // Short video (<= 25s) -> full clip
        let short = SmartTrimRecommender.recommendFromHeatmap([], duration: 22, targetLength: 20)
        #expect(short.startSeconds == 0)
        #expect(short.endSeconds == 22)

        // Zero duration -> safe 0..0
        let zero = SmartTrimRecommender.recommendFromHeatmap([], duration: 0)
        #expect(zero.startSeconds == 0 && zero.endSeconds == 0)
    }

    @Test func lumaRecommenderTrimsBlackIntroAndOutroAndHandlesAllBlack() {
        // Simulates a 180s clip with active bright footage only between 1s and 24s
        var samples: [(time: Double, luma: Double)] = []
        for s in stride(from: 0.0, through: 180.0, by: 1.0) {
            let luma: Double = (s >= 1.0 && s <= 24.0) ? 75.0 : 0.0
            samples.append((time: s, luma: luma))
        }

        let (rec, hasDarkEdges) = SmartTrimRecommender.recommendFromLumaSamples(samples, duration: 180)
        #expect(hasDarkEdges == true)
        #expect(rec.startSeconds >= 0.5 && rec.startSeconds <= 1.5)
        #expect(rec.endSeconds >= 23.5 && rec.endSeconds <= 24.5)

        // All-black video -> falls back safely to full duration
        let allBlack = [(0.0, 0.0), (5.0, 2.0), (10.0, 1.0)]
        let (blackRec, blackEdges) = SmartTrimRecommender.recommendFromLumaSamples(allBlack, duration: 10)
        #expect(blackEdges == false)
        #expect(blackRec.startSeconds == 0)
        #expect(blackRec.endSeconds == 10)
    }

    @Test func canonicalTimeRangeReturnsNilAtFullVideoEdges() throws {
        let full = TrimSelection(startSeconds: 0.05, endSeconds: 59.95, reason: nil)
        #expect(full.cmTimeRange(totalDuration: 60) == nil)

        let trimmed = TrimSelection(startSeconds: 5.0, endSeconds: 25.0, reason: nil)
        let range = try #require(trimmed.cmTimeRange(totalDuration: 60))
        #expect(abs(CMTimeGetSeconds(range.start) - 5.0) < 0.01)
        #expect(abs(CMTimeGetSeconds(range.duration) - 20.0) < 0.01)
    }

    @Test func parseMetadataExtractsHeatmapAndStoryboardWithoutInflatingHeight() throws {
        let json = """
        {
          "id": "vid123",
          "title": "Sample Music Video",
          "duration": 200.0,
          "formats": [
            {"ext": "mp4", "vcodec": "avc1.640028", "height": 1080},
            {
              "ext": "mhtml",
              "protocol": "mhtml",
              "format_note": "storyboard",
              "vcodec": "none",
              "width": 160,
              "height": 90,
              "rows": 5,
              "columns": 5,
              "fps": 0.5,
              "fragments": [
                {"url": "https://i.ytimg.com/sb/vid123/M0.jpg", "duration": 50.0},
                {"url": "https://i.ytimg.com/sb/vid123/M1.jpg", "duration": 50.0}
              ]
            },
            {
              "ext": "mhtml",
              "format_note": "storyboard",
              "vcodec": "none",
              "height": 4320
            }
          ],
          "heatmap": [
            {"start_time": 0.0, "end_time": 10.0, "value": 0.2},
            {"start_time": 60.0, "end_time": 80.0, "value": 1.0}
          ]
        }
        """.data(using: .utf8)!

        let meta = try YouTubeDownloadService.parseMetadataJSON(json)
        #expect(meta.maxAvailableHeight == 1080)
        #expect(meta.heatmap.count == 2)
        #expect(meta.heatmap[1].value == 1.0)

        let sb = try #require(meta.storyboard)
        #expect(sb.width == 160 && sb.height == 90)
        #expect(sb.rows == 5 && sb.columns == 5)
        #expect(sb.fragments.count == 2)
        #expect(sb.fragments[0].startTime == 0.0)
        #expect(sb.fragments[1].startTime == 50.0)
    }
}

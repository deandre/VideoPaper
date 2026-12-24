//
//  LocalVideoAnalyzerTests.swift
//  VideoPaperTests
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Testing
@testable import VideoPaper

struct LocalVideoAnalyzerTests {
    @Test func detectsDarkIntroAndOutroAndBuildsFilmstrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "VPLocalAnalyzeTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appending(path: "dark_edges.mov")
        let width = 320, height = 180, fps = 24, totalFrames = 96 // 4.0 seconds

        let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        // 0..1s black, 1..3s bright (180), 3..4s black
        for i in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            let buffer = try #require(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let isBright = i >= 24 && i < 72
                memset(base, isBright ? 180 : 0, CVPixelBufferGetBytesPerRow(buffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        #expect(writer.status == .completed)

        let analysis = try await LocalVideoAnalyzer.analyze(url: videoURL)
        #expect(!analysis.filmstripFrames.isEmpty)
        #expect(analysis.hasDarkEdges == true)
        #expect(analysis.recommendation.startSeconds >= 0.5 && analysis.recommendation.startSeconds <= 1.5)
        #expect(analysis.recommendation.endSeconds >= 2.5 && analysis.recommendation.endSeconds <= 3.5)
    }
}

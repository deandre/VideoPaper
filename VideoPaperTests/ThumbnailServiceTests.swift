//
//  ThumbnailServiceTests.swift
//  VideoPaperTests
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import AppKit
import Testing
@testable import VideoPaper

struct ThumbnailServiceTests {
    @Test func selectsBrightFrameOverBlackLeadingFadeIn() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "VPThumbTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appending(path: "fadein.mov")
        let width = 320, height = 180, fps = 24, totalFrames = 72 // 3.0 seconds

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

        // First 20 frames (~0.83s): pure black; frames 20..<72: bright light gray (200)
        for i in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            let buffer = try #require(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let fill: Int32 = i < 20 ? 0 : 200
                memset(base, fill, CVPixelBufferGetBytesPerRow(buffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        #expect(writer.status == .completed)

        let pngData = try await ThumbnailService.generatePNGData(for: videoURL)
        let image = try #require(NSImage(data: pngData))
        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))

        // Verify the selected thumbnail is bright (not the black leading frame)
        let raw = try #require(cg.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(raw))
        let bpp = cg.bitsPerPixel / 8
        let centerOffset = (cg.height / 2) * cg.bytesPerRow + (cg.width / 2) * bpp
        let sampleBrightness = Int(ptr[centerOffset])
        #expect(sampleBrightness > 120)
    }
}

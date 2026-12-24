//
//  BlackBarDetectorTests.swift
//  VideoPaperTests
//

import Foundation
import CoreGraphics
import AVFoundation
import CoreMedia
import Testing
@testable import VideoPaper

struct BlackBarDetectorTests {
    @Test("Detects pillarbox black bars on left and right")
    func detectsPillarbox() throws {
        // 320x180 with 40px black bars on left and right (12.5% each side)
        let image = try makeTestImage(width: 320, height: 180, activeRect: CGRect(x: 40, y: 0, width: 240, height: 180))
        let normalized = try #require(BlackBarDetector.detectNormalizedCropRect(from: [image]))

        #expect(normalized.minX > 0.11 && normalized.minX < 0.15)
        #expect(normalized.maxX > 0.85 && normalized.maxX < 0.89)
        #expect(normalized.minY == 0.0)
        #expect(normalized.maxY == 1.0)

        let pixel = try #require(BlackBarDetector.pixelCropRect(normalized: normalized, width: 3840, height: 2160))
        #expect(Int(pixel.minX) % 2 == 0)
        #expect(Int(pixel.width) % 2 == 0)
        #expect(Int(pixel.height) == 2160)
        #expect(pixel.width > 2700 && pixel.width < 3000)
    }

    @Test("Detects letterbox black bars on top and bottom")
    func detectsLetterbox() throws {
        // 320x180 with 24px black bars on top and bottom (~13.3% each)
        let image = try makeTestImage(width: 320, height: 180, activeRect: CGRect(x: 0, y: 24, width: 320, height: 132))
        let normalized = try #require(BlackBarDetector.detectNormalizedCropRect(from: [image]))

        #expect(normalized.minX == 0.0)
        #expect(normalized.maxX == 1.0)
        #expect(normalized.minY > 0.12 && normalized.minY < 0.16)
        #expect(normalized.maxY > 0.84 && normalized.maxY < 0.88)
    }

    @Test("Returns nil for full-bleed and all-black images")
    func ignoresFullBleedAndAllBlack() throws {
        let full = try makeTestImage(width: 320, height: 180, activeRect: CGRect(x: 0, y: 0, width: 320, height: 180))
        #expect(BlackBarDetector.detectNormalizedCropRect(from: [full]) == nil)

        let allBlack = try makeTestImage(width: 320, height: 180, activeRect: .zero)
        #expect(BlackBarDetector.detectNormalizedCropRect(from: [allBlack]) == nil)
    }

    @Test("Takes union across frames so a single dark frame does not over-crop")
    func usesUnionAcrossFrames() throws {
        let darkEdges = try makeTestImage(width: 320, height: 180, activeRect: CGRect(x: 60, y: 0, width: 200, height: 180))
        let fullFrame = try makeTestImage(width: 320, height: 180, activeRect: CGRect(x: 0, y: 0, width: 320, height: 180))
        #expect(BlackBarDetector.detectNormalizedCropRect(from: [darkEdges, fullFrame]) == nil)
    }

    @Test("TemporalHEVCEncoder crops pillarbox bars and emits valid 10-bit temporal HEVC")
    func encoderCropsPillarboxVideo() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "VideoPaperCropTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let inputURL = tempDir.appending(path: "pillarboxed.mov")
        let outputURL = tempDir.appending(path: "cropped.mov")
        try await writeSyntheticPillarboxVideo(to: inputURL, width: 320, height: 180, barWidth: 40, frameCount: 18)

        let detectedCrop = try #require(await BlackBarDetector.detect(url: inputURL))
        #expect(detectedCrop.width < 260 && detectedCrop.width > 220)
        #expect(Int(detectedCrop.height) == 180)

        let result = try await TemporalHEVCEncoder.encode(
            inputURL: inputURL,
            outputURL: outputURL,
            loopPreset: .off,
            cropRect: detectedCrop,
            skipDiskSpaceCheck: true
        )

        #expect(result.width == Int(detectedCrop.width))
        #expect(result.height == 180)
        #expect(result.width % 2 == 0)

        let report = try await QuickTimeAtomInspector.inspect(url: outputURL)
        #expect(report.isFullyCompatible)
        #expect(report.width == result.width)
        #expect(report.height == 180)
        // After cropping, no black bars should remain
        let secondPass = await BlackBarDetector.detect(url: outputURL)
        #expect(secondPass == nil)
    }

    // MARK: - Helpers

    private func makeTestImage(width: Int, height: Int, activeRect: CGRect) throws -> CGImage {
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

        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        if !activeRect.isEmpty {
            // Convert top-left activeRect into CGContext's bottom-left coordinates
            let cgRect = CGRect(
                x: activeRect.minX,
                y: CGFloat(height) - activeRect.maxY,
                width: activeRect.width,
                height: activeRect.height
            )
            ctx.setFillColor(red: 0.75, green: 0.65, blue: 0.55, alpha: 1)
            ctx.fill(cgRect)
        }

        guard let image = ctx.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }
        return image
    }

    private func writeSyntheticPillarboxVideo(
        to url: URL,
        width: Int,
        height: Int,
        barWidth: Int,
        frameCount: Int
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        for i in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            var pbOut: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pbOut)
            guard let pb = pbOut else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    for x in 0..<width {
                        let offset = y * bytesPerRow + x * 4
                        let inside = x >= barWidth && x < (width - barWidth)
                        ptr[offset + 0] = inside ? 200 : 0 // B
                        ptr[offset + 1] = inside ? 160 : 0 // G
                        ptr[offset + 2] = inside ? 120 : 0 // R
                        ptr[offset + 3] = 255              // A
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 24))
        }

        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
    }
}

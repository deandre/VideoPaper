//
//  TemporalHEVCEncoderTests.swift
//  VideoPaperTests
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Testing
@testable import VideoPaper

struct TemporalHEVCEncoderTests {
    /// Programmatically creates a synthetic H.264 `.mov` clip (no temporal sub-layers) for encoder & inspector testing.
    private static func createSyntheticVideo(
        at url: URL,
        width: Int,
        height: Int,
        fps: Int = 24,
        frameCount: Int = 24,
        transform: CGAffineTransform = .identity,
        includeSilentAudio: Bool = false
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.transform = transform
        videoInput.expectsMediaDataInRealTime = false

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if includeSilentAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = false
            writer.add(aInput)
            audioInput = aInput
        }

        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        for i in 0..<frameCount {
            while !videoInput.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                nil,
                &pb
            )
            #expect(status == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let fill = UInt8((i * 10) % 255)
                memset(base, Int32(fill), bytesPerRow * height)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps))
            #expect(adaptor.append(pixelBuffer, withPresentationTime: pts))
        }
        videoInput.markAsFinished()

        if let audioInput {
            // Append one silent PCM buffer so audio track is actually present
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 44_100,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var formatDesc: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
            if let formatDesc {
                let sampleCount = 1024
                var blockBuf: CMBlockBuffer?
                CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: sampleCount * 2,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: sampleCount * 2,
                    flags: 0,
                    blockBufferOut: &blockBuf
                )
                if let blockBuf {
                    CMBlockBufferFillDataBytes(with: 0, blockBuffer: blockBuf, offsetIntoDestination: 0, dataLength: sampleCount * 2)
                    var sampleBuf: CMSampleBuffer?
                    var timing = CMSampleTimingInfo(
                        duration: CMTime(value: 1, timescale: 44_100),
                        presentationTimeStamp: .zero,
                        decodeTimeStamp: .invalid
                    )
                    CMSampleBufferCreateReady(
                        allocator: kCFAllocatorDefault,
                        dataBuffer: blockBuf,
                        formatDescription: formatDesc,
                        sampleCount: sampleCount,
                        sampleTimingEntryCount: 1,
                        sampleTimingArray: &timing,
                        sampleSizeEntryCount: 0,
                        sampleSizeArray: nil,
                        sampleBufferOut: &sampleBuf
                    )
                    if let sampleBuf {
                        while !audioInput.isReadyForMoreMediaData {
                            try await Task.sleep(for: .milliseconds(2))
                        }
                        audioInput.append(sampleBuf)
                    }
                }
            }
            audioInput.markAsFinished()
        }

        await withCheckedContinuation { continuation in
            writer.finishWriting {
                continuation.resume()
            }
        }
        #expect(writer.status == .completed)
    }

    @Test func encodesStandardClipWithLoopPaddingAndTemporalAtoms() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VPEncodeTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let inputURL = dir.appending(path: "input.mov")
        let outputURL = dir.appending(path: "output.mov")

        try await Self.createSyntheticVideo(at: inputURL, width: 320, height: 180, fps: 24, frameCount: 24, includeSilentAudio: true)

        // Input H.264 clip should NOT pass temporal HEVC inspection
        let inputReport = try await QuickTimeAtomInspector.inspect(url: inputURL)
        #expect(inputReport.hasTemporalSampleGroups == false)
        #expect(inputReport.is10BitHEVC == false)

        // Encode with 2x loop padding
        let result = try await TemporalHEVCEncoder.encode(
            inputURL: inputURL,
            outputURL: outputURL,
            loopPreset: .off,
            explicitLoopCount: 2,
            skipDiskSpaceCheck: true
        )

        #expect(result.loopCount == 2)
        #expect(result.width == 320)
        #expect(result.height == 180)
        #expect(result.durationSeconds > 1.7 && result.durationSeconds < 2.4)

        // Output MUST have tscl + tsas temporal sample groups and 10-bit HEVC, and NO audio tracks
        let outputReport = try await QuickTimeAtomInspector.inspect(url: outputURL)
        #expect(outputReport.hasTemporalSampleGroups == true)
        #expect(outputReport.is10BitHEVC == true)

        let outAsset = AVURLAsset(url: outputURL)
        let audioTracks = try await outAsset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.isEmpty)
    }

    @Test func handlesOddDimensionsAndRotation() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VPOddRotateTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let inputURL = dir.appending(path: "rotated_odd.mov")
        let outputURL = dir.appending(path: "output.mov")

        // 322x182 with 90-degree rotation -> rendered 182x322; also test odd natural size 321x181 if H.264 accepts it,
        // or 322x182 rotated 90 degrees so preferredTransform baking is exercised.
        let rotate90 = CGAffineTransform(rotationAngle: .pi / 2)
        try await Self.createSyntheticVideo(at: inputURL, width: 322, height: 182, fps: 24, frameCount: 24, transform: rotate90)

        let result = try await TemporalHEVCEncoder.encode(
            inputURL: inputURL,
            outputURL: outputURL,
            loopPreset: .off,
            explicitLoopCount: 1,
            skipDiskSpaceCheck: true
        )

        // Rotated 90 deg -> width/height swapped and even
        #expect(result.width == 182)
        #expect(result.height == 322)

        let report = try await QuickTimeAtomInspector.inspect(url: outputURL)
        #expect(report.hasTemporalSampleGroups == true)
        #expect(report.is10BitHEVC == true)
    }

    @Test func cancellationCleansUpOutputFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VPCancelTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let inputURL = dir.appending(path: "input.mov")
        let outputURL = dir.appending(path: "cancelled.mov")
        try await Self.createSyntheticVideo(at: inputURL, width: 320, height: 180, fps: 24, frameCount: 24)

        let task = Task {
            try await TemporalHEVCEncoder.encode(
                inputURL: inputURL,
                outputURL: outputURL,
                loopPreset: .off,
                explicitLoopCount: 20,
                skipDiskSpaceCheck: true
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            #expect(!FileManager.default.fileExists(atPath: outputURL.path))
        }
    }

    @Test func trimsTimeRangeAndComputesLoopCountFromTrimmedDuration() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VPTrimTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let inputURL = dir.appending(path: "three_sec.mov")
        let outputURL = dir.appending(path: "trimmed_looped.mov")
        try await Self.createSyntheticVideo(at: inputURL, width: 320, height: 180, fps: 24, frameCount: 72)

        let trimRange = CMTimeRange(
            start: CMTime(seconds: 0.5, preferredTimescale: 600),
            duration: CMTime(seconds: 1.5, preferredTimescale: 600)
        )
        let result = try await TemporalHEVCEncoder.encode(
            inputURL: inputURL,
            outputURL: outputURL,
            loopPreset: .off,
            timeRange: trimRange,
            explicitLoopCount: 2,
            skipDiskSpaceCheck: true
        )

        #expect(result.durationSeconds > 2.6 && result.durationSeconds < 3.4)
        let report = try await QuickTimeAtomInspector.inspect(url: outputURL)
        #expect(report.hasTemporalSampleGroups == true)
        #expect(report.is10BitHEVC == true)

        // Invalid timeRange (<0.5s) must throw invalidTimeRange
        let tooShort = CMTimeRange(start: .zero, duration: CMTime(seconds: 0.2, preferredTimescale: 600))
        await #expect(throws: TemporalHEVCEncoderError.self) {
            _ = try await TemporalHEVCEncoder.encode(
                inputURL: inputURL,
                outputURL: dir.appending(path: "bad.mov"),
                loopPreset: .off,
                timeRange: tooShort,
                skipDiskSpaceCheck: true
            )
        }
    }
}

//
//  TemporalHEVCEncoder.swift
//  VideoPaper
//

import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import os

enum TemporalHEVCEncoderError: LocalizedError, Sendable {
    case noVideoTrack
    case invalidDuration(Double)
    case invalidTimeRange
    case insufficientDiskSpace(availableGB: Double, requiredGB: Double)
    case compressionSessionCreationFailed(OSStatus)
    case readerStartFailed(String)
    case writerStartFailed(String)
    case writerAppendFailed(String)
    case encodingFailed(String)
    case verificationFailed

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "The selected file does not contain a readable video track."
        case .invalidDuration(let seconds):
            return "Video duration (\(String(format: "%.2f", seconds))s) is too short or invalid."
        case .invalidTimeRange:
            return "Trim range is outside the video bounds or shorter than 0.5 seconds."
        case .insufficientDiskSpace(let available, let required):
            return String(format: "Not enough free disk space to encode (%.1f GB available, at least %.1f GB recommended).", available, required)
        case .compressionSessionCreationFailed(let status):
            return "Failed to initialize VideoToolbox HEVC encoder (OSStatus \(status))."
        case .readerStartFailed(let detail):
            return "Could not decode input video: \(detail)"
        case .writerStartFailed(let detail):
            return "Could not initialize output video writer: \(detail)"
        case .writerAppendFailed(let detail):
            return "Failed while writing encoded video frames: \(detail)"
        case .encodingFailed(let detail):
            return "Video encoding failed: \(detail)"
        case .verificationFailed:
            return "Encoded video failed temporal HEVC (tscl/tsas) verification."
        }
    }
}

struct TemporalHEVCEncodeResult: Sendable {
    let outputURL: URL
    let durationSeconds: Double
    let width: Int
    let height: Int
    let loopCount: Int
}

struct TemporalHEVCEncoder: Sendable {
    private static let minimumFreeDiskBytes: Int64 = 2 * 1_024 * 1_024 * 1_024 // 2 GB

    @concurrent
    static func encode(
        inputURL: URL,
        outputURL: URL,
        loopPreset: LoopPaddingPreset,
        timeRange: CMTimeRange? = nil,
        cropRect: CGRect? = nil,
        explicitLoopCount: Int? = nil,
        skipDiskSpaceCheck: Bool = false,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> TemporalHEVCEncodeResult {
        if !skipDiskSpaceCheck {
            try checkDiskSpace(at: outputURL.deletingLastPathComponent())
        }

        let asset = AVURLAsset(url: inputURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw TemporalHEVCEncoderError.noVideoTrack
        }

        let rawDuration = try await asset.load(.duration)
        let rawDurationSeconds = CMTimeGetSeconds(rawDuration)
        guard rawDurationSeconds.isFinite, rawDurationSeconds >= 0.5 else {
            throw TemporalHEVCEncoderError.invalidDuration(rawDurationSeconds)
        }

        let clampedTimeRange: CMTimeRange?
        let clipDurationSeconds: Double
        if let requested = timeRange {
            let startSec = CMTimeGetSeconds(requested.start)
            let reqDurSec = CMTimeGetSeconds(requested.duration)
            guard startSec.isFinite, reqDurSec.isFinite, startSec >= 0, startSec < rawDurationSeconds, reqDurSec > 0 else {
                throw TemporalHEVCEncoderError.invalidTimeRange
            }
            let endSec = min(startSec + reqDurSec, rawDurationSeconds)
            let effectiveDur = endSec - startSec
            guard effectiveDur >= 0.5 else {
                throw TemporalHEVCEncoderError.invalidTimeRange
            }
            clampedTimeRange = CMTimeRange(
                start: CMTime(seconds: startSec, preferredTimescale: 600),
                duration: CMTime(seconds: effectiveDur, preferredTimescale: 600)
            )
            clipDurationSeconds = effectiveDur
        } else {
            clampedTimeRange = nil
            clipDurationSeconds = rawDurationSeconds
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let rawWidth = Int(abs(transformedRect.width).rounded())
        let rawHeight = Int(abs(transformedRect.height).rounded())

        let sanitizedCrop: CGRect?
        if let cropRect,
           cropRect.width >= 16,
           cropRect.height >= 16,
           cropRect.minX >= 0,
           cropRect.minY >= 0,
           cropRect.maxX <= CGFloat(rawWidth) + 1,
           cropRect.maxY <= CGFloat(rawHeight) + 1 {
            let x = max(0, Int(cropRect.minX.rounded()))
            let y = max(0, Int(cropRect.minY.rounded()))
            let evenX = x - (x % 2)
            let evenY = y - (y % 2)
            let maxW = max(2, rawWidth - evenX)
            let maxH = max(2, rawHeight - evenY)
            let w = min(maxW, max(2, Int(cropRect.width.rounded())))
            let h = min(maxH, max(2, Int(cropRect.height.rounded())))
            let evenW = max(2, w - (w % 2))
            let evenH = max(2, h - (h % 2))
            if evenX > 0 || evenY > 0 || evenW < rawWidth - 1 || evenH < rawHeight - 1 {
                sanitizedCrop = CGRect(x: evenX, y: evenY, width: evenW, height: evenH)
            } else {
                sanitizedCrop = nil
            }
        } else {
            sanitizedCrop = nil
        }

        // HEVC 4:2:0 requires even pixel dimensions.
        let encodeWidth = sanitizedCrop.map { Int($0.width) } ?? max(2, rawWidth - (rawWidth % 2))
        let encodeHeight = sanitizedCrop.map { Int($0.height) } ?? max(2, rawHeight - (rawHeight % 2))

        let nominalFPS = try await resolveFrameRate(for: videoTrack, clipDurationSeconds: clipDurationSeconds)
        let loopCount = max(1, explicitLoopCount ?? loopPreset.loopCount(for: clipDurationSeconds))
        let bitrate = recommendedBitrate(width: encodeWidth, height: encodeHeight)

        let needsComposition = sanitizedCrop != nil ||
            !preferredTransform.isIdentity ||
            rawWidth != encodeWidth ||
            rawHeight != encodeHeight

        try? FileManager.default.removeItem(at: outputURL)

        let writerState = StreamWriterState(outputURL: outputURL)
        var sessionOut: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(encodeWidth),
            height: Int32(encodeHeight),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        guard createStatus == noErr, let session = sessionOut else {
            throw TemporalHEVCEncoderError.compressionSessionCreationFailed(createStatus)
        }
        defer {
            VTCompressionSessionInvalidate(session)
        }

        configureSession(session, fps: nominalFPS, bitrate: bitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)

        let totalExpectedFrames = max(1.0, clipDurationSeconds * nominalFPS * Double(loopCount))
        let inFlightLimiter = DispatchSemaphore(value: 6)
        let fallbackFrameDuration = CMTime(value: 1, timescale: Int32(max(1, nominalFPS.rounded())))

        var cumulativeOffset = CMTime.zero
        var totalFramesFed = 0

        do {
            for _ in 0..<loopCount {
                try Task.checkCancellation()

                let (reader, trackOutput) = try await makeReader(
                    asset: asset,
                    videoTrack: videoTrack,
                    useComposition: needsComposition,
                    renderSize: CGSize(width: encodeWidth, height: encodeHeight),
                    preferredTransform: preferredTransform,
                    orientedOrigin: transformedRect.origin,
                    cropRect: sanitizedCrop,
                    fps: nominalFPS,
                    timeRange: clampedTimeRange
                )

                var passFirstPTS: CMTime?
                var passLastPTS = CMTime.zero
                var passLastDuration = fallbackFrameDuration

                while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
                    try Task.checkCancellation()
                    if let failure = writerState.currentError() {
                        reader.cancelReading()
                        throw failure
                    }

                    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                        continue
                    }

                    let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    let firstPTS = passFirstPTS ?? rawPTS
                    if passFirstPTS == nil { passFirstPTS = rawPTS }

                    let relativePTS = CMTimeSubtract(rawPTS, firstPTS)
                    let outputPTS = CMTimeAdd(cumulativeOffset, relativePTS)

                    var frameDuration = CMSampleBufferGetDuration(sampleBuffer)
                    if !frameDuration.isValid || frameDuration.value <= 0 {
                        frameDuration = fallbackFrameDuration
                    }

                    passLastPTS = relativePTS
                    passLastDuration = frameDuration

                    inFlightLimiter.wait()

                    let encodeStatus = VTCompressionSessionEncodeFrame(
                        session,
                        imageBuffer: pixelBuffer,
                        presentationTimeStamp: outputPTS,
                        duration: frameDuration,
                        frameProperties: nil,
                        infoFlagsOut: nil
                    ) { status, _, compressedSampleBuffer in
                        defer { inFlightLimiter.signal() }
                        if status != noErr {
                            writerState.recordError(TemporalHEVCEncoderError.encodingFailed("VideoToolbox callback status \(status)"))
                            return
                        }
                        if let compressedSampleBuffer {
                            writerState.append(compressedSampleBuffer)
                        }
                    }

                    if encodeStatus != noErr {
                        inFlightLimiter.signal()
                        reader.cancelReading()
                        throw TemporalHEVCEncoderError.encodingFailed("EncodeFrame status \(encodeStatus)")
                    }

                    totalFramesFed += 1
                    if totalFramesFed % 15 == 0 {
                        onProgress?(min(0.95, Double(totalFramesFed) / totalExpectedFrames))
                    }
                }

                if reader.status == .failed {
                    throw TemporalHEVCEncoderError.readerStartFailed(reader.error?.localizedDescription ?? "Unknown reader error")
                }

                if passFirstPTS != nil {
                    cumulativeOffset = CMTimeAdd(cumulativeOffset, CMTimeAdd(passLastPTS, passLastDuration))
                }
            }

            try Task.checkCancellation()

            // Flush all trailing temporal-layer frames BEFORE finishing AVAssetWriter
            let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            if completeStatus != noErr {
                throw TemporalHEVCEncoderError.encodingFailed("CompleteFrames status \(completeStatus)")
            }

            try await writerState.finish()
        } catch {
            writerState.cancelAndCleanup()
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }

        // Verify temporal sample groups (tscl/tsas) and 10-bit HEVC were emitted
        let report = try await QuickTimeAtomInspector.inspect(url: outputURL)
        guard report.hasTemporalSampleGroups else {
            try? FileManager.default.removeItem(at: outputURL)
            throw TemporalHEVCEncoderError.verificationFailed
        }

        onProgress?(1.0)
        return TemporalHEVCEncodeResult(
            outputURL: outputURL,
            durationSeconds: report.durationSeconds,
            width: encodeWidth,
            height: encodeHeight,
            loopCount: loopCount
        )
    }

    private static func configureSession(_ session: VTCompressionSession, fps: Double, bitrate: Int) {
        let clampedFPS = max(2.0, min(fps, 240.0))
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanTrue),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: clampedFPS)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: Int(clampedFPS * 5.0))),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate)),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
            // Temporal scalability (2 sub-layers) -> emits tscl/tsas sample groups required by WallpaperExtensionKit
            (kVTCompressionPropertyKey_AllowTemporalCompression, kCFBooleanTrue),
            (kVTCompressionPropertyKey_BaseLayerFrameRate, NSNumber(value: clampedFPS / 2.0))
        ]
        for (key, value) in properties {
            VTSessionSetProperty(session, key: key, value: value)
        }
    }

    private static func makeReader(
        asset: AVURLAsset,
        videoTrack: AVAssetTrack,
        useComposition: Bool,
        renderSize: CGSize,
        preferredTransform: CGAffineTransform,
        orientedOrigin: CGPoint,
        cropRect: CGRect?,
        fps: Double,
        timeRange: CMTimeRange?
    ) async throws -> (AVAssetReader, AVAssetReaderOutput) {
        let reader = try AVAssetReader(asset: asset)
        if let timeRange {
            reader.timeRange = timeRange
        }
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]

        let output: AVAssetReaderOutput
        if useComposition {
            let composition: AVVideoComposition
            if let cropRect {
                let duration = try await asset.load(.duration)
                let normalizedTransform = preferredTransform.concatenating(
                    CGAffineTransform(translationX: -orientedOrigin.x, y: -orientedOrigin.y)
                )
                let cropTransform = normalizedTransform.concatenating(
                    CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y)
                )
                let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
                layerInstruction.setTransform(cropTransform, at: .zero)

                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
                instruction.layerInstructions = [layerInstruction]

                let mutableComp = AVMutableVideoComposition()
                mutableComp.renderSize = renderSize
                mutableComp.frameDuration = CMTime(value: 1, timescale: Int32(max(1, fps.rounded())))
                mutableComp.instructions = [instruction]
                composition = mutableComp
            } else {
                var config = try await AVVideoComposition.Configuration(for: asset)
                config.renderSize = renderSize
                config.frameDuration = CMTime(value: 1, timescale: Int32(max(1, fps.rounded())))
                composition = AVVideoComposition(configuration: config)
            }
            let compOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: outputSettings)
            compOutput.videoComposition = composition
            compOutput.alwaysCopiesSampleData = false
            output = compOutput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
            trackOutput.alwaysCopiesSampleData = false
            output = trackOutput
        }

        reader.add(output)
        guard reader.startReading() else {
            throw TemporalHEVCEncoderError.readerStartFailed(reader.error?.localizedDescription ?? "startReading returned false")
        }
        return (reader, output)
    }

    private static func resolveFrameRate(for track: AVAssetTrack, clipDurationSeconds: Double) async throws -> Double {
        let nominal = Double(try await track.load(.nominalFrameRate))
        if nominal >= 2.0 && nominal.isFinite {
            return nominal
        }
        let minFrameDur = try await track.load(.minFrameDuration)
        let minSeconds = CMTimeGetSeconds(minFrameDur)
        if minSeconds.isFinite && minSeconds > 0 {
            let derived = 1.0 / minSeconds
            if derived >= 2.0 && derived <= 240.0 {
                return derived
            }
        }
        return 30.0
    }

    private static func recommendedBitrate(width: Int, height: Int) -> Int {
        let pixels = width * height
        if pixels >= 3840 * 2160 {
            return 12_000_000
        } else if pixels >= 2560 * 1440 {
            return 8_000_000
        } else if pixels >= 1920 * 1080 {
            return 6_000_000
        } else {
            return 4_000_000
        }
    }

    private static func checkDiskSpace(at directoryURL: URL) throws {
        let values = try directoryURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values.volumeAvailableCapacityForImportantUsage, available < minimumFreeDiskBytes {
            let availGB = Double(available) / 1_073_741_824.0
            let reqGB = Double(minimumFreeDiskBytes) / 1_073_741_824.0
            throw TemporalHEVCEncoderError.insufficientDiskSpace(availableGB: availGB, requiredGB: reqGB)
        }
    }
}

/// Serializes AVAssetWriter setup, backpressure-aware sample appending, and completion across VideoToolbox callback threads.
private final class StreamWriterState: @unchecked Sendable {
    private let outputURL: URL
    private let queue = DispatchQueue(label: "com.deandre.VideoPaper.StreamWriter")
    private let errorLock = OSAllocatedUnfairLock<Error?>(initialState: nil)

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var started = false
    private var cancelled = false

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func currentError() -> Error? {
        errorLock.withLock { $0 }
    }

    func recordError(_ error: Error) {
        errorLock.withLock { current in
            if current == nil {
                current = error
            }
        }
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        queue.sync {
            guard !cancelled, currentError() == nil, CMSampleBufferDataIsReady(sampleBuffer) else { return }

            if !started {
                guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
                do {
                    let w = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
                    let inp = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formatDescription)
                    inp.expectsMediaDataInRealTime = false
                    guard w.canAdd(inp) else {
                        recordError(TemporalHEVCEncoderError.writerStartFailed("Cannot add video input to AVAssetWriter"))
                        return
                    }
                    w.add(inp)
                    guard w.startWriting() else {
                        recordError(TemporalHEVCEncoderError.writerStartFailed(w.error?.localizedDescription ?? "startWriting failed"))
                        return
                    }
                    w.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                    self.writer = w
                    self.input = inp
                    self.started = true
                } catch {
                    recordError(TemporalHEVCEncoderError.writerStartFailed(error.localizedDescription))
                    return
                }
            }

            guard let input, let writer else { return }
            while !input.isReadyForMoreMediaData && !cancelled && currentError() == nil {
                Thread.sleep(forTimeInterval: 0.001)
            }
            guard !cancelled, currentError() == nil else { return }

            if !input.append(sampleBuffer) {
                recordError(TemporalHEVCEncoderError.writerAppendFailed(writer.error?.localizedDescription ?? "append returned false"))
            }
        }
    }

    func finish() async throws {
        if let err = currentError() {
            throw err
        }

        let (writerToFinish, inputToFinish): (AVAssetWriter?, AVAssetWriterInput?) = queue.sync {
            (self.writer, self.input)
        }

        guard let writerToFinish, let inputToFinish else {
            throw TemporalHEVCEncoderError.encodingFailed("No video frames were written.")
        }

        inputToFinish.markAsFinished()
        await withCheckedContinuation { continuation in
            writerToFinish.finishWriting {
                continuation.resume()
            }
        }

        if let err = currentError() {
            throw err
        }
        if writerToFinish.status != .completed {
            throw TemporalHEVCEncoderError.encodingFailed(writerToFinish.error?.localizedDescription ?? "AVAssetWriter status \(writerToFinish.status.rawValue)")
        }
    }

    func cancelAndCleanup() {
        queue.sync {
            cancelled = true
            writer?.cancelWriting()
        }
    }
}

//
//  QuickTimeAtomInspector.swift
//  VideoPaper
//

import Foundation
import AVFoundation
import CoreMedia

struct VideoCompatibilityReport: Sendable, Equatable {
    let hasTemporalSampleGroups: Bool
    let is10BitHEVC: Bool
    let width: Int
    let height: Int
    let nominalFPS: Double
    let durationSeconds: Double

    /// True if the file already meets Apple's macOS aerial requirements (10-bit HEVC + tscl/tsas).
    var isFullyCompatible: Bool {
        hasTemporalSampleGroups && is10BitHEVC
    }

    func needsEncoding(for preset: LoopPaddingPreset, hasTrimRange: Bool = false, hasCropRect: Bool = false) -> Bool {
        if hasTrimRange || hasCropRect { return true }
        if !isFullyCompatible { return true }
        if preset.loopCount(for: durationSeconds) > 1 { return true }
        return false
    }
}

struct QuickTimeAtomInspector: Sendable {
    private struct BoxHeader {
        let type: String
        let offset: UInt64
        let size: UInt64
        let headerSize: UInt64
        var payloadStart: UInt64 { offset + headerSize }
        var end: UInt64 { offset + size }
    }

    @concurrent
    static func inspect(url: URL) async throws -> VideoCompatibilityReport {
        let hasTemporalGroups = inspectTemporalSampleGroups(at: url)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let durationSeconds = max(0, CMTimeGetSeconds(duration).isFinite ? CMTimeGetSeconds(duration) : 0)

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = videoTracks.first else {
            return VideoCompatibilityReport(
                hasTemporalSampleGroups: hasTemporalGroups,
                is10BitHEVC: false,
                width: 0,
                height: 0,
                nominalFPS: 0,
                durationSeconds: durationSeconds
            )
        }

        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let width = Int(abs(transformedRect.width).rounded())
        let height = Int(abs(transformedRect.height).rounded())

        let fps = Double(try await track.load(.nominalFrameRate))
        let formatDescriptions = try await track.load(.formatDescriptions)
        let is10BitHEVC = formatDescriptions.contains { isHEVCMain10($0) }

        return VideoCompatibilityReport(
            hasTemporalSampleGroups: hasTemporalGroups,
            is10BitHEVC: is10BitHEVC,
            width: width,
            height: height,
            nominalFPS: fps,
            durationSeconds: durationSeconds
        )
    }

    /// Streams ISO-BMFF / QuickTime boxes using FileHandle seeks (never loads the entire video into RAM).
    /// Returns true iff a video track's `stbl` contains both `sgpd` and (`csgm` or `sbgp`) for both `tscl` and `tsas`.
    static func inspectTemporalSampleGroups(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize >= 8 else { return false }

        // Find top-level `moov`
        guard let moov = findFirstBox(named: "moov", in: handle, start: 0, end: fileSize) else {
            return false
        }

        // Iterate every `trak` inside `moov` (audio/other tracks may precede the video track)
        for trak in iterateBoxes(in: handle, start: moov.payloadStart, end: moov.end) where trak.type == "trak" {
            guard let mdia = findFirstBox(named: "mdia", in: handle, start: trak.payloadStart, end: trak.end) else {
                continue
            }

            // Check direct `mdia -> hdlr` for handler_type == "vide" (ignore `minf -> hdlr` which is "alis")
            guard let hdlr = findFirstBox(named: "hdlr", in: handle, start: mdia.payloadStart, end: mdia.end),
                  isVideoHandler(hdlr, in: handle) else {
                continue
            }

            guard let minf = findFirstBox(named: "minf", in: handle, start: mdia.payloadStart, end: mdia.end),
                  let stbl = findFirstBox(named: "stbl", in: handle, start: minf.payloadStart, end: minf.end) else {
                continue
            }

            var sgpdTypes = Set<String>()
            var mappingTypes = Set<String>()

            for box in iterateBoxes(in: handle, start: stbl.payloadStart, end: stbl.end) {
                guard box.type == "sgpd" || box.type == "csgm" || box.type == "sbgp" else { continue }
                // FullBox: 4-byte version/flags followed by 4-byte grouping_type
                guard box.end >= box.payloadStart + 8,
                      let data = readBytes(from: handle, at: box.payloadStart + 4, count: 4),
                      let groupingType = String(data: data, encoding: .isoLatin1) else {
                    continue
                }
                if box.type == "sgpd" {
                    sgpdTypes.insert(groupingType)
                } else {
                    mappingTypes.insert(groupingType)
                }
            }

            if sgpdTypes.contains("tscl") && sgpdTypes.contains("tsas") &&
               mappingTypes.contains("tscl") && mappingTypes.contains("tsas") {
                return true
            }
        }

        return false
    }

    private static func isVideoHandler(_ hdlr: BoxHeader, in handle: FileHandle) -> Bool {
        // FullBox: version/flags (4) + pre_defined/component_type (4) + handler_type (4)
        guard hdlr.end >= hdlr.payloadStart + 12,
              let data = readBytes(from: handle, at: hdlr.payloadStart + 8, count: 4),
              let handlerType = String(data: data, encoding: .isoLatin1) else {
            return false
        }
        return handlerType == "vide"
    }

    private static func findFirstBox(named name: String, in handle: FileHandle, start: UInt64, end: UInt64) -> BoxHeader? {
        for box in iterateBoxes(in: handle, start: start, end: end) where box.type == name {
            return box
        }
        return nil
    }

    private static func iterateBoxes(in handle: FileHandle, start: UInt64, end: UInt64) -> [BoxHeader] {
        var result: [BoxHeader] = []
        var cursor = start

        while cursor + 8 <= end {
            guard let headerData = readBytes(from: handle, at: cursor, count: 8), headerData.count == 8 else {
                break
            }

            let rawSize = UInt64(headerData.readBigEndianUInt32(at: 0))
            let type = String(data: headerData.subdata(in: 4..<8), encoding: .isoLatin1) ?? ""
            var boxSize = rawSize
            var headerSize: UInt64 = 8

            if rawSize == 1 {
                guard cursor + 16 <= end,
                      let extData = readBytes(from: handle, at: cursor + 8, count: 8),
                      extData.count == 8 else {
                    break
                }
                boxSize = extData.readBigEndianUInt64(at: 0)
                headerSize = 16
            } else if rawSize == 0 {
                boxSize = end - cursor
            }

            guard boxSize >= headerSize, cursor + boxSize <= end else {
                break
            }

            result.append(BoxHeader(type: type, offset: cursor, size: boxSize, headerSize: headerSize))
            cursor += boxSize
        }

        return result
    }

    private static func readBytes(from handle: FileHandle, at offset: UInt64, count: Int) -> Data? {
        do {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count)
        } catch {
            return nil
        }
    }

    private static func isHEVCMain10(_ description: CMFormatDescription) -> Bool {
        let subType = CMFormatDescriptionGetMediaSubType(description)
        guard subType == kCMVideoCodecType_HEVC || subType == kCMVideoCodecType_HEVCWithAlpha else {
            return false
        }

        if let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] {
            if let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
               let hvcc = atoms["hvcC"] as? Data,
               hvcc.count >= 18 {
                // HEVCDecoderConfigurationRecord:
                // byte 1: general_profile_space(2) | general_tier_flag(1) | general_profile_idc(5)
                // byte 17: reserved(5) | bitDepthLumaMinus8(3)
                let profileIDC = hvcc[1] & 0x1F
                let bitDepthLumaMinus8 = hvcc[17] & 0x07
                if profileIDC == 2 || bitDepthLumaMinus8 >= 2 {
                    return true
                }
            }
            if let bits = extensions[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int, bits >= 10 {
                return true
            }
        }
        return false
    }
}

private extension Data {
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 {
            value = (value << 8) | UInt32(self[offset + i])
        }
        return value
    }

    func readBigEndianUInt64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(self[offset + i])
        }
        return value
    }
}

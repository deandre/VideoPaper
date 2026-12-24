//
//  CustomWallpaper.swift
//  VideoPaper
//

import Foundation

struct CustomWallpaper: Sendable, Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var showInTopLevel: Bool
    var includeInShuffle: Bool
    var preferredOrder: Int
    var mediaRevision: Int
    var durationSeconds: Double
    var isTemporalHEVC: Bool
    var createdAt: Date

    var idString: String {
        id.uuidString.uppercased()
    }

    var videoFileName: String {
        "\(idString).mov"
    }

    var thumbnailFileName: String {
        "\(idString).png"
    }

    init(
        id: UUID = UUID(),
        name: String,
        showInTopLevel: Bool = true,
        includeInShuffle: Bool = false,
        preferredOrder: Int = 0,
        mediaRevision: Int = 1,
        durationSeconds: Double = 0,
        isTemporalHEVC: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.showInTopLevel = showInTopLevel
        self.includeInShuffle = includeInShuffle
        self.preferredOrder = preferredOrder
        self.mediaRevision = mediaRevision
        self.durationSeconds = durationSeconds
        self.isTemporalHEVC = isTemporalHEVC
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded())
    }
}

struct LibraryManifest: Sendable, Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var wallpapers: [CustomWallpaper]

    init(schemaVersion: Int = currentSchemaVersion, wallpapers: [CustomWallpaper] = []) {
        self.schemaVersion = schemaVersion
        self.wallpapers = wallpapers
    }
}

enum LoopPaddingPreset: String, CaseIterable, Identifiable, Sendable {
    case off
    case threeMinutes
    case fiveMinutes

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off (Original)"
        case .threeMinutes: "3 min"
        case .fiveMinutes: "5 min (Recommended)"
        }
    }

    var targetDurationSeconds: Double? {
        switch self {
        case .off: nil
        case .threeMinutes: 180
        case .fiveMinutes: 300
        }
    }

    func loopCount(for clipDurationSeconds: Double) -> Int {
        guard let target = targetDurationSeconds, clipDurationSeconds > 0 else { return 1 }
        if clipDurationSeconds >= target { return 1 }
        let rawCount = Int(ceil(target / clipDurationSeconds))
        return max(1, min(rawCount, 120))
    }
}

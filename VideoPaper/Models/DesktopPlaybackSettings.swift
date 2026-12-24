//
//  DesktopPlaybackSettings.swift
//  VideoPaper
//

import Foundation

struct DesktopPlaybackSettings: Sendable, Codable, Equatable {
    var isEnabled: Bool
    var activeWallpaperID: UUID?
    var pauseInLowPowerMode: Bool
    var pauseOnBattery: Bool

    init(
        isEnabled: Bool = false,
        activeWallpaperID: UUID? = nil,
        pauseInLowPowerMode: Bool = true,
        pauseOnBattery: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.activeWallpaperID = activeWallpaperID
        self.pauseInLowPowerMode = pauseInLowPowerMode
        self.pauseOnBattery = pauseOnBattery
    }
}

struct SystemPlaybackConditions: Sendable, Equatable {
    var isScreenLocked: Bool = false
    var isSystemSleeping: Bool = false
    var isLowPowerMode: Bool = false
    var isOnBattery: Bool = false
}

struct DesktopPauseReason: OptionSet, Sendable, Equatable {
    let rawValue: Int

    static let screenLocked   = DesktopPauseReason(rawValue: 1 << 0)
    static let systemSleeping = DesktopPauseReason(rawValue: 1 << 1)
    static let lowPowerMode   = DesktopPauseReason(rawValue: 1 << 2)
    static let onBattery      = DesktopPauseReason(rawValue: 1 << 3)
    static let userPaused     = DesktopPauseReason(rawValue: 1 << 4)

    var summaryLabel: String? {
        if contains(.userPaused) { return "Paused" }
        if contains(.screenLocked) { return "Paused (Screen Locked)" }
        if contains(.systemSleeping) { return "Paused (Sleeping)" }
        if contains(.lowPowerMode) { return "Paused (Low Power Mode)" }
        if contains(.onBattery) { return "Paused (On Battery)" }
        return nil
    }
}

enum DesktopPlaybackPolicy {
    static func evaluate(
        settings: DesktopPlaybackSettings,
        conditions: SystemPlaybackConditions,
        isUserPaused: Bool,
        hasActiveWallpaper: Bool
    ) -> (pauseReasons: DesktopPauseReason, shouldPlay: Bool) {
        guard settings.isEnabled, hasActiveWallpaper else {
            return ([], false)
        }

        var reasons: DesktopPauseReason = []
        if isUserPaused {
            reasons.insert(.userPaused)
        }
        if conditions.isScreenLocked {
            reasons.insert(.screenLocked)
        }
        if conditions.isSystemSleeping {
            reasons.insert(.systemSleeping)
        }
        if settings.pauseInLowPowerMode && conditions.isLowPowerMode {
            reasons.insert(.lowPowerMode)
        }
        if settings.pauseOnBattery && conditions.isOnBattery {
            reasons.insert(.onBattery)
        }

        return (reasons, reasons.isEmpty)
    }
}

final class DesktopPlaybackSettingsStore {
    private static let settingsKey = "com.deandre.VideoPaper.desktopPlaybackSettings"
    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func load() -> DesktopPlaybackSettings {
        guard let data = userDefaults.data(forKey: Self.settingsKey),
              let decoded = try? JSONDecoder().decode(DesktopPlaybackSettings.self, from: data) else {
            return DesktopPlaybackSettings()
        }
        return decoded
    }

    func save(_ settings: DesktopPlaybackSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            userDefaults.set(data, forKey: Self.settingsKey)
        }
    }
}

//
//  WallpaperServiceRestarter.swift
//  VideoPaper
//

import Foundation
import AppKit

enum WallpaperServiceRestartError: LocalizedError, Sendable {
    case failedToRestartAgent(Int32)

    var errorDescription: String? {
        switch self {
        case .failedToRestartAgent(let code):
            return "Failed to restart WallpaperAgent (exit code \(code))."
        }
    }
}

struct WallpaperServiceRestarter: Sendable {
    private static let backgroundProcesses = [
        "WallpaperAerialsExtension",
        "WallpaperImageExtension",
        "WallpaperLegacyExtension",
        "WallpaperAgent"
    ]

    private static let settingsPaneProcess = "Wallpaper"

    static func targetProcesses(isSystemSettingsRunning: Bool) -> [String] {
        if isSystemSettingsRunning {
            return backgroundProcesses
        }
        return [
            "WallpaperAerialsExtension",
            "WallpaperImageExtension",
            "WallpaperLegacyExtension",
            settingsPaneProcess,
            "WallpaperAgent"
        ]
    }

    @concurrent
    static func restartWallpaperServices() async throws {
        let isSettingsRunning = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.systempreferences")
            .contains { !$0.isTerminated }

        for processName in targetProcesses(isSystemSettingsRunning: isSettingsRunning) {
            let status = try runPkill(exactName: processName)
            // Exit code 0 = signaled, 1 = no matching processes (normal when System Settings is closed)
            if status != 0 && status != 1 && processName == "WallpaperAgent" {
                throw WallpaperServiceRestartError.failedToRestartAgent(status)
            }
        }
    }

    private static func runPkill(exactName: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        process.arguments = ["-x", exactName]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

//
//  WallpaperServiceRestarterTests.swift
//  VideoPaperTests
//

import Testing
@testable import VideoPaper

struct WallpaperServiceRestarterTests {
    @Test("Omits System Settings Wallpaper extension when System Settings is open")
    func omitsSettingsExtensionWhenSystemSettingsIsRunning() {
        let targets = WallpaperServiceRestarter.targetProcesses(isSystemSettingsRunning: true)
        #expect(!targets.contains("Wallpaper"))
        #expect(targets.contains("WallpaperAgent"))
        #expect(targets.contains("WallpaperAerialsExtension"))
        #expect(targets.contains("WallpaperImageExtension"))
        #expect(targets.contains("WallpaperLegacyExtension"))
    }

    @Test("Includes cached Wallpaper extension when System Settings is closed")
    func includesSettingsExtensionWhenSystemSettingsIsClosed() {
        let targets = WallpaperServiceRestarter.targetProcesses(isSystemSettingsRunning: false)
        #expect(targets.contains("Wallpaper"))
        #expect(targets.contains("WallpaperAgent"))
    }
}

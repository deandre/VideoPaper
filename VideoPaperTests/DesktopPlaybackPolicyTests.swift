//
//  DesktopPlaybackPolicyTests.swift
//  VideoPaperTests
//

import Foundation
import Testing
@testable import VideoPaper

@MainActor
private final class MockDesktopPlaybackController: DesktopPlaybackControlling {
    struct StartCall: Equatable {
        let url: URL
        let revision: Int
    }

    private(set) var startCalls: [StartCall] = []
    private(set) var playStates: [Bool] = []
    private(set) var ensureVisibleCount = 0
    private(set) var stopCount = 0

    func start(videoURL: URL, revision: Int) {
        startCalls.append(StartCall(url: videoURL, revision: revision))
    }

    func setPlaying(_ shouldPlay: Bool) {
        playStates.append(shouldPlay)
    }

    func ensureWindowsVisible() {
        ensureVisibleCount += 1
    }

    func stop() {
        stopCount += 1
    }
}

struct DesktopPlaybackPolicyTests {
    @Test func settingsDefaultsAndPersistenceRoundTrip() throws {
        let suiteName = "com.deandre.VideoPaperTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = DesktopPlaybackSettingsStore(userDefaults: defaults)
        let initial = store.load()
        #expect(initial.isEnabled == false)
        #expect(initial.activeWallpaperID == nil)
        #expect(initial.pauseInLowPowerMode == true)
        #expect(initial.pauseOnBattery == false)

        let id = UUID()
        let updated = DesktopPlaybackSettings(
            isEnabled: true,
            activeWallpaperID: id,
            pauseInLowPowerMode: false,
            pauseOnBattery: true
        )
        store.save(updated)
        #expect(store.load() == updated)
    }

    @Test func policyEvaluatesAllPauseConditionsAndToggles() {
        var settings = DesktopPlaybackSettings(
            isEnabled: true,
            activeWallpaperID: UUID(),
            pauseInLowPowerMode: true,
            pauseOnBattery: false
        )
        var conditions = SystemPlaybackConditions()

        // Normal active playback
        var result = DesktopPlaybackPolicy.evaluate(
            settings: settings,
            conditions: conditions,
            isUserPaused: false,
            hasActiveWallpaper: true
        )
        #expect(result.shouldPlay == true)
        #expect(result.pauseReasons.isEmpty)

        // Screen lock pauses playback
        conditions.isScreenLocked = true
        result = DesktopPlaybackPolicy.evaluate(settings: settings, conditions: conditions, isUserPaused: false, hasActiveWallpaper: true)
        #expect(result.shouldPlay == false)
        #expect(result.pauseReasons.contains(.screenLocked))
        conditions.isScreenLocked = false

        // Low Power Mode pauses when enabled, resumes when toggle disabled
        conditions.isLowPowerMode = true
        result = DesktopPlaybackPolicy.evaluate(settings: settings, conditions: conditions, isUserPaused: false, hasActiveWallpaper: true)
        #expect(result.shouldPlay == false)
        #expect(result.pauseReasons.contains(.lowPowerMode))

        settings.pauseInLowPowerMode = false
        result = DesktopPlaybackPolicy.evaluate(settings: settings, conditions: conditions, isUserPaused: false, hasActiveWallpaper: true)
        #expect(result.shouldPlay == true)
        #expect(result.pauseReasons.isEmpty)
        conditions.isLowPowerMode = false

        // Battery pauses only when pauseOnBattery is true
        conditions.isOnBattery = true
        result = DesktopPlaybackPolicy.evaluate(settings: settings, conditions: conditions, isUserPaused: false, hasActiveWallpaper: true)
        #expect(result.shouldPlay == true)

        settings.pauseOnBattery = true
        result = DesktopPlaybackPolicy.evaluate(settings: settings, conditions: conditions, isUserPaused: false, hasActiveWallpaper: true)
        #expect(result.shouldPlay == false)
        #expect(result.pauseReasons.contains(.onBattery))

        // Disabled settings never play
        settings.isEnabled = false
        result = DesktopPlaybackPolicy.evaluate(settings: settings, conditions: SystemPlaybackConditions(), isUserPaused: false, hasActiveWallpaper: true)
        #expect(result.shouldPlay == false)
        #expect(result.pauseReasons.isEmpty)
    }

    @Test func launchAgentManagerCreatesAndRemovesPlist() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VPLaunchAgentTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = LaunchAgentManager(
            launchAgentsDirectoryURL: tempDir,
            executablePathProvider: { URL(fileURLWithPath: "/Applications/VideoPaper.app/Contents/MacOS/VideoPaper") }
        )

        #expect(manager.isEnabled == false)
        try manager.setEnabled(true)
        #expect(manager.isEnabled == true)
        #expect(FileManager.default.fileExists(atPath: manager.plistURL.path))

        let plistData = try Data(contentsOf: manager.plistURL)
        let plistDict = try #require(PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any])
        let args = try #require(plistDict["ProgramArguments"] as? [String])
        #expect(args == ["/Applications/VideoPaper.app/Contents/MacOS/VideoPaper", "--background"])

        // Verify refreshIfEnabled upgrades a legacy plist missing --background
        let legacyPlist: [String: Any] = [
            "Label": LaunchAgentManager.label,
            "ProgramArguments": ["/Applications/VideoPaper.app/Contents/MacOS/VideoPaper"],
            "RunAtLoad": true
        ]
        let legacyData = try PropertyListSerialization.data(fromPropertyList: legacyPlist, format: .xml, options: 0)
        try legacyData.write(to: manager.plistURL, options: .atomic)

        try manager.refreshIfEnabled()
        let upgradedData = try Data(contentsOf: manager.plistURL)
        let upgradedDict = try #require(PropertyListSerialization.propertyList(from: upgradedData, options: [], format: nil) as? [String: Any])
        let upgradedArgs = try #require(upgradedDict["ProgramArguments"] as? [String])
        #expect(upgradedArgs == ["/Applications/VideoPaper.app/Contents/MacOS/VideoPaper", "--background"])

        try manager.setEnabled(false)
        #expect(manager.isEnabled == false)
        #expect(!FileManager.default.fileExists(atPath: manager.plistURL.path))
    }

    @Test @MainActor func coordinatorDesktopPlaybackLifecycleAndDeletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VPCoordDesktopTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let libDir = root.appending(path: "library", directoryHint: .isDirectory)
        let aerialsDir = root.appending(path: "aerials", directoryHint: .isDirectory)
        let manifestDir = aerialsDir.appending(path: "manifest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        let minimalManifest = #"{"version":1,"localizationVersion":"1","initialAssetCount":0,"categories":[],"assets":[]}"#
        try minimalManifest.data(using: .utf8)!.write(to: manifestDir.appending(path: "entries.json"))

        let suiteName = "com.deandre.VideoPaperCoordTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let libraryStore = try WallpaperLibraryStore(baseDirectoryURL: libDir)
        let manifestStore = AerialManifestStore(aerialsRootURL: aerialsDir, backupManifestURL: nil, manageSystemDefaults: false)
        let settingsStore = DesktopPlaybackSettingsStore(userDefaults: defaults)
        let mockPlayback = MockDesktopPlaybackController()

        // Seed two wallpapers on disk
        let wp1 = CustomWallpaper(name: "One", preferredOrder: 0, durationSeconds: 180)
        let wp2 = CustomWallpaper(name: "Two", preferredOrder: 1, durationSeconds: 200)
        for wp in [wp1, wp2] {
            let stage = try await libraryStore.makeStagingDirectory(for: wp.id)
            let v = stage.appending(path: wp.videoFileName)
            try Data("video".utf8).write(to: v)
            try await libraryStore.commitMedia(for: wp, stagedVideoURL: v, thumbnailPNGData: Data("thumb".utf8))
        }
        try await libraryStore.saveManifest(LibraryManifest(wallpapers: [wp1, wp2]))

        let coordinator = WallpaperCoordinator(
            libraryStore: libraryStore,
            manifestStore: manifestStore,
            desktopPlayback: mockPlayback,
            settingsStore: settingsStore,
            policyMonitor: nil,
            enablePolicyMonitor: false,
            launchAgentManager: LaunchAgentManager(launchAgentsDirectoryURL: root.appending(path: "agents", directoryHint: .isDirectory)),
            restartServices: {}
        )

        await coordinator.loadIfNeeded()
        #expect(coordinator.wallpapers.count == 2)

        // Start desktop playback for wp1
        coordinator.startDesktopPlayback(for: wp1.id)
        #expect(coordinator.activeDesktopWallpaper?.id == wp1.id)
        #expect(coordinator.isDesktopActivelyPlaying == true)
        #expect(mockPlayback.startCalls.count == 1)
        #expect(mockPlayback.playStates.last == true)

        // Deleting inactive wallpaper wp2 keeps wp1 playing
        await coordinator.deleteWallpaper(id: wp2.id)
        #expect(coordinator.activeDesktopWallpaper?.id == wp1.id)
        #expect(mockPlayback.stopCount == 0)

        // Deleting active wallpaper wp1 stops desktop playback cleanly
        await coordinator.deleteWallpaper(id: wp1.id)
        #expect(coordinator.activeDesktopWallpaper == nil)
        #expect(coordinator.isDesktopActivelyPlaying == false)
        #expect(mockPlayback.stopCount == 1)
        #expect(settingsStore.load().isEnabled == false)
        #expect(settingsStore.load().activeWallpaperID == nil)
    }

    @Test @MainActor func terminationInterceptionPolicyAllowsExplicitIdleAndSystemQuits() {
        // Intercepts accidental Quit only when desktop playback is active and quit is neither explicit nor system-initiated
        #expect(VideoPaperAppDelegate.shouldInterceptTermination(
            explicitQuit: false,
            hasActiveDesktopWallpaper: true,
            isSystemPowerOrLogoutEvent: false
        ) == true)

        // Menu bar explicit Quit always terminates
        #expect(VideoPaperAppDelegate.shouldInterceptTermination(
            explicitQuit: true,
            hasActiveDesktopWallpaper: true,
            isSystemPowerOrLogoutEvent: false
        ) == false)

        // Idle (no active desktop wallpaper) always terminates
        #expect(VideoPaperAppDelegate.shouldInterceptTermination(
            explicitQuit: false,
            hasActiveDesktopWallpaper: false,
            isSystemPowerOrLogoutEvent: false
        ) == false)

        // macOS logout/restart/shutdown always terminates
        #expect(VideoPaperAppDelegate.shouldInterceptTermination(
            explicitQuit: false,
            hasActiveDesktopWallpaper: true,
            isSystemPowerOrLogoutEvent: true
        ) == false)
    }

    @Test @MainActor func loadReconcilesStaleActiveWallpaperID() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VPStaleActiveTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.deandre.VideoPaperStaleTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = DesktopPlaybackSettingsStore(userDefaults: defaults)
        settingsStore.save(DesktopPlaybackSettings(isEnabled: true, activeWallpaperID: UUID()))

        let libraryStore = try WallpaperLibraryStore(baseDirectoryURL: root.appending(path: "lib", directoryHint: .isDirectory))
        let manifestStore = AerialManifestStore(aerialsRootURL: root.appending(path: "aerials", directoryHint: .isDirectory), manageSystemDefaults: false)
        let mockPlayback = MockDesktopPlaybackController()

        let coordinator = WallpaperCoordinator(
            libraryStore: libraryStore,
            manifestStore: manifestStore,
            desktopPlayback: mockPlayback,
            settingsStore: settingsStore,
            policyMonitor: nil,
            enablePolicyMonitor: false,
            restartServices: {}
        )

        await coordinator.loadIfNeeded()
        #expect(coordinator.desktopPlaybackSettings.isEnabled == false)
        #expect(coordinator.desktopPlaybackSettings.activeWallpaperID == nil)
        #expect(mockPlayback.stopCount == 1)
    }
}

//
//  JsonWallpaperCoordinator.swift
//  VideoPaper
//

import Foundation
import AppKit
import SwiftUI
import CoreMedia

struct ActiveImportJob: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let replacingWallpaperID: UUID?
    var progress: Double
    var stage: String
}

@MainActor
@Observable
final class WallpaperCoordinator {
    private(set) var wallpapers: [CustomWallpaper] = []
    private(set) var isLoaded = false
    private(set) var isSyncing = false
    private(set) var isDriftDetected = false
    private(set) var activeImportJob: ActiveImportJob?
    private(set) var thumbnailCache: [UUID: NSImage] = [:]
    var errorAlertItem: Error?

    // Continuous Desktop Playback state
    private(set) var desktopPlaybackSettings: DesktopPlaybackSettings
    private(set) var desktopPauseReasons: DesktopPauseReason = []
    private(set) var isDesktopActivelyPlaying = false
    private(set) var isUserPaused = false
    private(set) var launchAtLoginEnabled: Bool
    private(set) var youTubeCookieSource: YouTubeCookieSource

    private let libraryStore: WallpaperLibraryStore
    private let manifestStore: AerialManifestStore
    private let desktopPlayback: any DesktopPlaybackControlling
    private let settingsStore: DesktopPlaybackSettingsStore
    private let cookieSettingsStore: YouTubeCookieSettingsStore
    private let policyMonitor: DesktopPlaybackPolicyMonitor?
    private let launchAgentManager: LaunchAgentManager
    private let youTubeDownloader: any YouTubeDownloading
    private let restartServices: @Sendable () async throws -> Void

    private var systemConditions = SystemPlaybackConditions()
    private var importTask: Task<Void, Never>?
    private var activeSyncTask: Task<Void, Never>?
    private var hasStartedLoad = false

    var sortedWallpapers: [CustomWallpaper] {
        wallpapers.sorted { $0.preferredOrder < $1.preferredOrder }
    }

    var activeDesktopWallpaper: CustomWallpaper? {
        guard desktopPlaybackSettings.isEnabled,
              let activeID = desktopPlaybackSettings.activeWallpaperID else {
            return nil
        }
        return wallpapers.first(where: { $0.id == activeID })
    }

    var desktopStatusSummary: String {
        guard let active = activeDesktopWallpaper else {
            return "Desktop Playback Off"
        }
        if let pauseLabel = desktopPauseReasons.summaryLabel {
            return "\(pauseLabel) · \(active.name)"
        }
        return "Playing · \(active.name)"
    }

    init(
        libraryStore: WallpaperLibraryStore? = nil,
        manifestStore: AerialManifestStore? = nil,
        desktopPlayback: (any DesktopPlaybackControlling)? = nil,
        settingsStore: DesktopPlaybackSettingsStore = DesktopPlaybackSettingsStore(),
        cookieSettingsStore: YouTubeCookieSettingsStore = YouTubeCookieSettingsStore(),
        policyMonitor: DesktopPlaybackPolicyMonitor? = nil,
        enablePolicyMonitor: Bool = true,
        launchAgentManager: LaunchAgentManager = LaunchAgentManager(),
        youTubeDownloader: any YouTubeDownloading = YouTubeDownloadService(),
        restartServices: (@Sendable () async throws -> Void)? = nil
    ) {
        let resolvedLibrary: WallpaperLibraryStore
        if let libraryStore {
            resolvedLibrary = libraryStore
        } else {
            do {
                resolvedLibrary = try WallpaperLibraryStore()
            } catch {
                let fallback = FileManager.default.temporaryDirectory.appending(path: "VideoPaperFallback", directoryHint: .isDirectory)
                resolvedLibrary = try! WallpaperLibraryStore(baseDirectoryURL: fallback)
            }
        }
        self.libraryStore = resolvedLibrary
        self.manifestStore = manifestStore ?? AerialManifestStore(backupManifestURL: resolvedLibrary.backupManifestURL())
        self.desktopPlayback = desktopPlayback ?? DesktopPlaybackController()
        self.settingsStore = settingsStore
        self.cookieSettingsStore = cookieSettingsStore
        self.policyMonitor = policyMonitor ?? (enablePolicyMonitor ? DesktopPlaybackPolicyMonitor() : nil)
        self.launchAgentManager = launchAgentManager
        self.youTubeDownloader = youTubeDownloader
        self.restartServices = restartServices ?? {
            try await WallpaperServiceRestarter.restartWallpaperServices()
        }

        self.desktopPlaybackSettings = settingsStore.load()
        self.youTubeCookieSource = cookieSettingsStore.load()
        self.launchAtLoginEnabled = launchAgentManager.isEnabled
    }

    func videoURL(for wallpaper: CustomWallpaper) -> URL {
        libraryStore.videoURL(for: wallpaper)
    }

    func loadIfNeeded() async {
        guard !hasStartedLoad else { return }
        hasStartedLoad = true
        await load()
    }

    func load() async {
        do {
            let manifest = try await libraryStore.loadManifest()
            self.wallpapers = manifest.wallpapers.sorted { $0.preferredOrder < $1.preferredOrder }
            self.isLoaded = true

            // Restore or reconcile continuous desktop playback right after manifest loads
            reconcileAndRestoreDesktopPlayback()

            await libraryStore.sweepOrphans(keeping: self.wallpapers)
            await loadAllThumbnails()

            if await manifestStore.manifestExists() {
                self.isDriftDetected = (try? await manifestStore.detectDrift(expectedWallpapers: self.wallpapers)) ?? false
            } else if !self.wallpapers.isEmpty {
                self.isDriftDetected = true
            }
        } catch {
            self.isLoaded = true
            self.errorAlertItem = error
        }
    }

    // MARK: - Continuous Desktop Playback Controls

    func startDesktopPlayback(for wallpaperID: UUID) {
        guard let wallpaper = wallpapers.first(where: { $0.id == wallpaperID }) else { return }
        let url = libraryStore.videoURL(for: wallpaper)
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorAlertItem = WallpaperLibraryError.mediaFileNotFound(url)
            return
        }

        isUserPaused = false
        desktopPlaybackSettings.isEnabled = true
        desktopPlaybackSettings.activeWallpaperID = wallpaper.id
        settingsStore.save(desktopPlaybackSettings)

        startPolicyMonitorIfNeeded()
        desktopPlayback.start(videoURL: url, revision: wallpaper.mediaRevision)
        applyDesktopPlaybackPolicy()
    }

    func stopDesktopPlayback() {
        isUserPaused = false
        desktopPlaybackSettings.isEnabled = false
        settingsStore.save(desktopPlaybackSettings)

        policyMonitor?.stop()
        desktopPlayback.stop()
        desktopPauseReasons = []
        isDesktopActivelyPlaying = false
    }

    func toggleUserPaused() {
        guard desktopPlaybackSettings.isEnabled, activeDesktopWallpaper != nil else { return }
        isUserPaused.toggle()
        applyDesktopPlaybackPolicy()
    }

    func setPauseInLowPowerMode(_ enabled: Bool) {
        desktopPlaybackSettings.pauseInLowPowerMode = enabled
        settingsStore.save(desktopPlaybackSettings)
        applyDesktopPlaybackPolicy()
    }

    func setPauseOnBattery(_ enabled: Bool) {
        desktopPlaybackSettings.pauseOnBattery = enabled
        settingsStore.save(desktopPlaybackSettings)
        applyDesktopPlaybackPolicy()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchAgentManager.setEnabled(enabled)
            launchAtLoginEnabled = launchAgentManager.isEnabled
        } catch {
            launchAtLoginEnabled = launchAgentManager.isEnabled
            errorAlertItem = error
        }
    }

    func refreshLaunchAgentIfNeeded() {
        try? launchAgentManager.refreshIfEnabled()
    }

    func ensureDesktopWindowsVisible() {
        desktopPlayback.ensureWindowsVisible()
    }

    func shutdownDesktopPlayback() {
        policyMonitor?.stop()
        desktopPlayback.stop()
        desktopPauseReasons = []
        isDesktopActivelyPlaying = false
    }

    private func reconcileAndRestoreDesktopPlayback() {
        guard desktopPlaybackSettings.isEnabled else { return }
        guard let activeID = desktopPlaybackSettings.activeWallpaperID,
              let wallpaper = wallpapers.first(where: { $0.id == activeID }),
              FileManager.default.fileExists(atPath: libraryStore.videoURL(for: wallpaper).path) else {
            // Reconcile stale/missing active wallpaper cleanly
            desktopPlaybackSettings.isEnabled = false
            desktopPlaybackSettings.activeWallpaperID = nil
            settingsStore.save(desktopPlaybackSettings)
            desktopPlayback.stop()
            return
        }

        startPolicyMonitorIfNeeded()
        desktopPlayback.start(videoURL: libraryStore.videoURL(for: wallpaper), revision: wallpaper.mediaRevision)
        applyDesktopPlaybackPolicy()
    }

    private func startPolicyMonitorIfNeeded() {
        policyMonitor?.start { [weak self] conditions in
            self?.systemConditions = conditions
            self?.applyDesktopPlaybackPolicy()
        }
        if let monitor = policyMonitor {
            systemConditions = monitor.conditions
        }
    }

    private func applyDesktopPlaybackPolicy() {
        let evaluation = DesktopPlaybackPolicy.evaluate(
            settings: desktopPlaybackSettings,
            conditions: systemConditions,
            isUserPaused: isUserPaused,
            hasActiveWallpaper: activeDesktopWallpaper != nil
        )
        desktopPauseReasons = evaluation.pauseReasons
        isDesktopActivelyPlaying = evaluation.shouldPlay
        desktopPlayback.setPlaying(evaluation.shouldPlay)
    }

    // MARK: - Import, Metadata & Sync

    func inspectVideo(at url: URL) async throws -> VideoCompatibilityReport {
        try await QuickTimeAtomInspector.inspect(url: url)
    }

    func isYtDlpAvailable() -> Bool {
        youTubeDownloader.locateYtDlp() != nil
    }

    func setYouTubeCookieSource(_ source: YouTubeCookieSource) {
        youTubeCookieSource = source
        cookieSettingsStore.save(source)
    }

    func fetchYouTubeMetadata(for url: URL) async throws -> YouTubeVideoMetadata {
        try await youTubeDownloader.fetchMetadata(for: url, cookieSource: youTubeCookieSource)
    }

    func startImport(
        sourceURL: URL,
        name: String,
        loopPreset: LoopPaddingPreset,
        timeRange: CMTimeRange? = nil,
        autoCropBlackBars: Bool = true,
        replacingWallpaperID: UUID? = nil,
        onComplete: ((UUID) -> Void)? = nil
    ) {
        guard activeImportJob == nil else { return }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? (sourceURL.absoluteString.readableFileName ?? "Custom Wallpaper") : trimmedName

        activeImportJob = ActiveImportJob(
            title: displayName,
            replacingWallpaperID: replacingWallpaperID,
            progress: 0,
            stage: "Analyzing video…"
        )

        importTask = Task { [weak self] in
            guard let self else { return }
            await self.runLocalImport(
                sourceURL: sourceURL,
                displayName: displayName,
                loopPreset: loopPreset,
                timeRange: timeRange,
                autoCropBlackBars: autoCropBlackBars,
                replacingWallpaperID: replacingWallpaperID,
                onComplete: onComplete
            )
        }
    }

    func startYouTubeImport(
        url: URL,
        metadata: YouTubeVideoMetadata,
        name: String,
        qualityPreset: YouTubeQualityPreset,
        timeRange: CMTimeRange?,
        loopPreset: LoopPaddingPreset,
        keepSourceFile: Bool,
        autoCropBlackBars: Bool = true,
        onComplete: ((UUID) -> Void)? = nil
    ) {
        guard activeImportJob == nil else { return }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? metadata.title : trimmedName

        activeImportJob = ActiveImportJob(
            title: displayName,
            replacingWallpaperID: nil,
            progress: 0,
            stage: "Downloading from YouTube…"
        )

        importTask = Task { [weak self] in
            guard let self else { return }
            await self.runYouTubeImport(
                url: url,
                metadata: metadata,
                displayName: displayName,
                qualityPreset: qualityPreset,
                timeRange: timeRange,
                loopPreset: loopPreset,
                keepSourceFile: keepSourceFile,
                autoCropBlackBars: autoCropBlackBars,
                onComplete: onComplete
            )
        }
    }

    /// Detects and crops baked-in black pillarbox/letterbox bars from an already-imported wallpaper.
    /// Calls `onResult(true)` if cropped, or `onResult(false)` if no black bars were detected.
    func cropBlackBars(for wallpaperID: UUID, onResult: ((Bool) -> Void)? = nil) {
        guard activeImportJob == nil,
              let wallpaper = wallpapers.first(where: { $0.id == wallpaperID }) else { return }

        let videoURL = libraryStore.videoURL(for: wallpaper)
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            errorAlertItem = WallpaperLibraryError.mediaFileNotFound(videoURL)
            return
        }

        activeImportJob = ActiveImportJob(
            title: wallpaper.name,
            replacingWallpaperID: wallpaper.id,
            progress: 0.05,
            stage: "Detecting black bars…"
        )

        importTask = Task { [weak self] in
            guard let self else { return }
            var stagingDir: URL?
            defer {
                if let stagingDir {
                    Task { await self.libraryStore.removeItemIfExists(at: stagingDir) }
                }
                self.activeImportJob = nil
                self.importTask = nil
            }

            do {
                guard let cropRect = await BlackBarDetector.detect(url: videoURL) else {
                    onResult?(false)
                    return
                }
                try Task.checkCancellation()

                let staging = try await libraryStore.makeStagingDirectory(for: wallpaper.id)
                stagingDir = staging
                try await encodeAndCommit(
                    sourceURL: videoURL,
                    targetID: wallpaper.id,
                    stagingDir: staging,
                    displayName: wallpaper.name,
                    loopPreset: .off,
                    timeRange: nil,
                    autoCropBlackBars: false,
                    explicitCropRect: cropRect,
                    replacingWallpaperID: wallpaper.id,
                    progressRange: 0.08...0.95,
                    onComplete: { _ in onResult?(true) }
                )
            } catch is CancellationError {
                // Canceled cleanly
            } catch {
                self.errorAlertItem = error
            }
        }
    }

    func cancelActiveImport() {
        importTask?.cancel()
        importTask = nil
    }

    private func runLocalImport(
        sourceURL: URL,
        displayName: String,
        loopPreset: LoopPaddingPreset,
        timeRange: CMTimeRange?,
        autoCropBlackBars: Bool,
        replacingWallpaperID: UUID?,
        onComplete: ((UUID) -> Void)?
    ) async {
        let targetID = replacingWallpaperID ?? UUID()
        var stagingDir: URL?

        defer {
            if let stagingDir {
                Task { await libraryStore.removeItemIfExists(at: stagingDir) }
            }
            self.activeImportJob = nil
            self.importTask = nil
        }

        do {
            let staging = try await libraryStore.makeStagingDirectory(for: targetID)
            stagingDir = staging
            try await encodeAndCommit(
                sourceURL: sourceURL,
                targetID: targetID,
                stagingDir: staging,
                displayName: displayName,
                loopPreset: loopPreset,
                timeRange: timeRange,
                autoCropBlackBars: autoCropBlackBars,
                replacingWallpaperID: replacingWallpaperID,
                progressRange: 0.0...0.95,
                onComplete: onComplete
            )
        } catch is CancellationError {
            // User canceled cleanly
        } catch {
            self.errorAlertItem = error
        }
    }

    private func runYouTubeImport(
        url: URL,
        metadata: YouTubeVideoMetadata,
        displayName: String,
        qualityPreset: YouTubeQualityPreset,
        timeRange: CMTimeRange?,
        loopPreset: LoopPaddingPreset,
        keepSourceFile: Bool,
        autoCropBlackBars: Bool,
        onComplete: ((UUID) -> Void)?
    ) async {
        let targetID = UUID()
        var stagingDir: URL?

        defer {
            if let stagingDir {
                Task { await libraryStore.removeItemIfExists(at: stagingDir) }
            }
            self.activeImportJob = nil
            self.importTask = nil
        }

        do {
            let staging = try await libraryStore.makeStagingDirectory(for: targetID)
            stagingDir = staging

            let downloadedURL = try await youTubeDownloader.download(
                url: url,
                maxHeight: qualityPreset.rawValue,
                cookieSource: youTubeCookieSource,
                outputDirectory: staging,
                onProgress: { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        if let fraction {
                            self?.activeImportJob?.progress = fraction * 0.40
                            self?.activeImportJob?.stage = "Downloading from YouTube (\(Int((fraction * 100).rounded()))%)…"
                        } else {
                            self?.activeImportJob?.stage = "Downloading from YouTube…"
                        }
                    }
                }
            )

            try Task.checkCancellation()

            if keepSourceFile {
                _ = try await libraryStore.saveSourceFile(
                    from: downloadedURL,
                    title: displayName,
                    videoID: metadata.id
                )
            }

            activeImportJob?.stage = "Preparing video for encoding…"
            activeImportJob?.progress = 0.42

            let normalized = try await youTubeDownloader.normalizeIfNeeded(
                inputURL: downloadedURL,
                trimRange: timeRange,
                outputDirectory: staging
            )
            try Task.checkCancellation()

            let remainingTrimRange = normalized.wasPreTrimmed ? nil : timeRange
            try await encodeAndCommit(
                sourceURL: normalized.url,
                targetID: targetID,
                stagingDir: staging,
                displayName: displayName,
                loopPreset: loopPreset,
                timeRange: remainingTrimRange,
                autoCropBlackBars: autoCropBlackBars,
                replacingWallpaperID: nil,
                progressRange: 0.45...0.95,
                onComplete: onComplete
            )
        } catch is CancellationError {
            // User canceled cleanly
        } catch {
            self.errorAlertItem = error
        }
    }

    private func encodeAndCommit(
        sourceURL: URL,
        targetID: UUID,
        stagingDir: URL,
        displayName: String,
        loopPreset: LoopPaddingPreset,
        timeRange: CMTimeRange?,
        autoCropBlackBars: Bool = false,
        explicitCropRect: CGRect? = nil,
        replacingWallpaperID: UUID?,
        progressRange: ClosedRange<Double>,
        onComplete: ((UUID) -> Void)?
    ) async throws {
        let report = try await QuickTimeAtomInspector.inspect(url: sourceURL)
        try Task.checkCancellation()

        let resolvedCropRect: CGRect?
        if let explicitCropRect {
            resolvedCropRect = explicitCropRect
        } else if autoCropBlackBars {
            activeImportJob?.stage = "Checking for black bars…"
            resolvedCropRect = await BlackBarDetector.detect(url: sourceURL, timeRange: timeRange)
        } else {
            resolvedCropRect = nil
        }
        try Task.checkCancellation()

        let stagedVideoURL = stagingDir.appending(path: "\(targetID.uuidString.uppercased()).mov")
        let effectiveDuration = timeRange.map { CMTimeGetSeconds($0.duration) } ?? report.durationSeconds

        let finalDuration: Double
        if report.needsEncoding(for: loopPreset, hasTrimRange: timeRange != nil, hasCropRect: resolvedCropRect != nil) {
            let loops = loopPreset.loopCount(for: effectiveDuration)
            let cropSuffix = resolvedCropRect != nil ? " (cropping black bars)" : ""
            activeImportJob?.stage = loops > 1
                ? "Encoding 10-bit temporal HEVC (\(loops)× loop)\(cropSuffix)…"
                : "Encoding 10-bit temporal HEVC\(cropSuffix)…"

            let span = progressRange.upperBound - progressRange.lowerBound
            let result = try await TemporalHEVCEncoder.encode(
                inputURL: sourceURL,
                outputURL: stagedVideoURL,
                loopPreset: loopPreset,
                timeRange: timeRange,
                cropRect: resolvedCropRect,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.activeImportJob?.progress = progressRange.lowerBound + (progress * span)
                    }
                }
            )
            finalDuration = result.durationSeconds
        } else {
            activeImportJob?.stage = "Copying compatible temporal HEVC video…"
            activeImportJob?.progress = progressRange.lowerBound + (progressRange.upperBound - progressRange.lowerBound) * 0.6
            try FileManager.default.copyItem(at: sourceURL, to: stagedVideoURL)
            finalDuration = report.durationSeconds
        }

        try Task.checkCancellation()
        activeImportJob?.stage = "Generating thumbnail…"
        activeImportJob?.progress = 0.96

        let thumbData = try await ThumbnailService.generatePNGData(for: stagedVideoURL)

        try Task.checkCancellation()
        activeImportJob?.stage = "Syncing to System Settings…"
        activeImportJob?.progress = 0.99

        let updatedWallpaper: CustomWallpaper
        if let replacingID = replacingWallpaperID,
           let idx = wallpapers.firstIndex(where: { $0.id == replacingID }) {
            var existing = wallpapers[idx]
            existing.mediaRevision += 1
            existing.durationSeconds = finalDuration
            existing.isTemporalHEVC = true
            if !displayName.isEmpty && existing.name.isEmpty {
                existing.name = displayName
            }
            try await libraryStore.commitMedia(for: existing, stagedVideoURL: stagedVideoURL, thumbnailPNGData: thumbData)
            wallpapers[idx] = existing
            updatedWallpaper = existing

            if desktopPlaybackSettings.isEnabled && desktopPlaybackSettings.activeWallpaperID == existing.id {
                desktopPlayback.start(videoURL: libraryStore.videoURL(for: existing), revision: existing.mediaRevision)
                applyDesktopPlaybackPolicy()
            }
        } else {
            let nextOrder = (wallpapers.map(\.preferredOrder).max() ?? -1) + 1
            let created = CustomWallpaper(
                id: targetID,
                name: displayName,
                showInTopLevel: true,
                includeInShuffle: false,
                preferredOrder: nextOrder,
                mediaRevision: 1,
                durationSeconds: finalDuration,
                isTemporalHEVC: true
            )
            try await libraryStore.commitMedia(for: created, stagedVideoURL: stagedVideoURL, thumbnailPNGData: thumbData)
            wallpapers.append(created)
            updatedWallpaper = created
        }

        if let image = NSImage(data: thumbData) {
            thumbnailCache[updatedWallpaper.id] = image
        }

        try await persistAndSync(forceMediaIDs: [updatedWallpaper.id])
        onComplete?(updatedWallpaper.id)
    }

    func updateMetadata(_ wallpaper: CustomWallpaper) async {
        guard let idx = wallpapers.firstIndex(where: { $0.id == wallpaper.id }) else { return }
        wallpapers[idx] = wallpaper
        do {
            try await persistAndSync()
        } catch {
            self.errorAlertItem = error
        }
    }

    func updateThumbnail(for wallpaperID: UUID, from imageURL: URL) async {
        guard let idx = wallpapers.firstIndex(where: { $0.id == wallpaperID }) else { return }
        do {
            let pngData = try await ThumbnailService.convertImageToPNGData(from: imageURL)
            var wp = wallpapers[idx]
            wp.mediaRevision += 1
            try await libraryStore.saveThumbnail(pngData, for: wp)
            wallpapers[idx] = wp
            if let image = NSImage(data: pngData) {
                thumbnailCache[wp.id] = image
            }
            try await persistAndSync(forceMediaIDs: [wp.id])
        } catch {
            self.errorAlertItem = error
        }
    }

    func reorderWallpapers(from source: IndexSet, to destination: Int) {
        var ordered = sortedWallpapers
        ordered.move(fromOffsets: source, toOffset: destination)
        for index in ordered.indices {
            ordered[index].preferredOrder = index
        }
        wallpapers = ordered
    }

    func commitReorder() async {
        do {
            try await persistAndSync()
        } catch {
            self.errorAlertItem = error
        }
    }

    func deleteWallpaper(id: UUID) async {
        guard let idx = wallpapers.firstIndex(where: { $0.id == id }) else { return }

        // Stop desktop playback BEFORE unlinking the video file so AVPlayer releases its FD cleanly
        if desktopPlaybackSettings.activeWallpaperID == id {
            stopDesktopPlayback()
            desktopPlaybackSettings.activeWallpaperID = nil
            settingsStore.save(desktopPlaybackSettings)
        }

        let removed = wallpapers.remove(at: idx)
        thumbnailCache.removeValue(forKey: id)

        var ordered = sortedWallpapers
        for index in ordered.indices {
            ordered[index].preferredOrder = index
        }
        wallpapers = ordered

        await libraryStore.deleteMedia(for: removed)
        do {
            try await persistAndSync(deletedIDs: [removed.id])
        } catch {
            self.errorAlertItem = error
        }
    }

    func resyncAllToSystem() async {
        do {
            try await persistAndSync(forceMediaIDs: Set(wallpapers.map(\.id)))
        } catch {
            self.errorAlertItem = error
        }
    }

    func openWallpaperSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func persistAndSync(
        deletedIDs: [UUID] = [],
        forceMediaIDs: Set<UUID> = []
    ) async throws {
        if let activeSyncTask {
            await activeSyncTask.value
        }

        isSyncing = true
        defer { isSyncing = false }

        let snapshot = sortedWallpapers
        let manifest = LibraryManifest(wallpapers: snapshot)
        try await libraryStore.saveManifest(manifest)

        let sources = snapshot.map { wp in
            SyncSourceFile(
                wallpaper: wp,
                libraryVideoURL: libraryStore.videoURL(for: wp),
                libraryThumbnailURL: libraryStore.thumbnailURL(for: wp)
            )
        }

        try await manifestStore.sync(
            sources: sources,
            deletedIDs: deletedIDs,
            forceMediaIDs: forceMediaIDs
        )
        try await restartServices()
        self.isDriftDetected = false
    }

    private func loadAllThumbnails() async {
        for wp in wallpapers {
            let url = libraryStore.thumbnailURL(for: wp)
            if let data = try? await Self.readFileData(at: url),
               let image = NSImage(data: data) {
                thumbnailCache[wp.id] = image
            }
        }
    }

    @concurrent
    private static func readFileData(at url: URL) async throws -> Data {
        try Data(contentsOf: url)
    }
}

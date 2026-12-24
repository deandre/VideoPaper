//
//  JsonWallpaperCoordinator.swift
//  VideoPaper
//

import Foundation
import AppKit
import SwiftUI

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

    private let libraryStore: WallpaperLibraryStore
    private let manifestStore: AerialManifestStore
    private var importTask: Task<Void, Never>?
    private var activeSyncTask: Task<Void, Never>?

    var sortedWallpapers: [CustomWallpaper] {
        wallpapers.sorted { $0.preferredOrder < $1.preferredOrder }
    }

    init(
        libraryStore: WallpaperLibraryStore? = nil,
        manifestStore: AerialManifestStore? = nil
    ) {
        let resolvedLibrary: WallpaperLibraryStore
        if let libraryStore {
            resolvedLibrary = libraryStore
        } else {
            do {
                resolvedLibrary = try WallpaperLibraryStore()
            } catch {
                // Fallback to temp directory if App Support is unexpectedly unavailable
                let fallback = FileManager.default.temporaryDirectory.appending(path: "VideoPaperFallback", directoryHint: .isDirectory)
                resolvedLibrary = try! WallpaperLibraryStore(baseDirectoryURL: fallback)
            }
        }
        self.libraryStore = resolvedLibrary
        self.manifestStore = manifestStore ?? AerialManifestStore(backupManifestURL: resolvedLibrary.backupManifestURL())
    }

    func videoURL(for wallpaper: CustomWallpaper) -> URL {
        libraryStore.videoURL(for: wallpaper)
    }

    func load() async {
        do {
            let manifest = try await libraryStore.loadManifest()
            self.wallpapers = manifest.wallpapers.sorted { $0.preferredOrder < $1.preferredOrder }
            await libraryStore.sweepOrphans(keeping: self.wallpapers)
            await loadAllThumbnails()

            if await manifestStore.manifestExists() {
                self.isDriftDetected = (try? await manifestStore.detectDrift(expectedWallpapers: self.wallpapers)) ?? false
            } else if !self.wallpapers.isEmpty {
                self.isDriftDetected = true
            }
            self.isLoaded = true
        } catch {
            self.isLoaded = true
            self.errorAlertItem = error
        }
    }

    func inspectVideo(at url: URL) async throws -> VideoCompatibilityReport {
        try await QuickTimeAtomInspector.inspect(url: url)
    }

    func startImport(
        sourceURL: URL,
        name: String,
        loopPreset: LoopPaddingPreset,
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
            await self.runImport(
                sourceURL: sourceURL,
                displayName: displayName,
                loopPreset: loopPreset,
                replacingWallpaperID: replacingWallpaperID,
                onComplete: onComplete
            )
        }
    }

    func cancelActiveImport() {
        importTask?.cancel()
        importTask = nil
    }

    private func runImport(
        sourceURL: URL,
        displayName: String,
        loopPreset: LoopPaddingPreset,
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
            let report = try await QuickTimeAtomInspector.inspect(url: sourceURL)
            try Task.checkCancellation()

            let staging = try await libraryStore.makeStagingDirectory(for: targetID)
            stagingDir = staging
            let stagedVideoURL = staging.appending(path: "\(targetID.uuidString.uppercased()).mov")

            let finalDuration: Double
            if report.needsEncoding(for: loopPreset) {
                let loops = loopPreset.loopCount(for: report.durationSeconds)
                activeImportJob?.stage = loops > 1
                    ? "Encoding 10-bit temporal HEVC (\(loops)× loop)…"
                    : "Encoding 10-bit temporal HEVC…"

                let result = try await TemporalHEVCEncoder.encode(
                    inputURL: sourceURL,
                    outputURL: stagedVideoURL,
                    loopPreset: loopPreset,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.activeImportJob?.progress = progress
                        }
                    }
                )
                finalDuration = result.durationSeconds
            } else {
                activeImportJob?.stage = "Copying compatible temporal HEVC video…"
                activeImportJob?.progress = 0.6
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
        } catch is CancellationError {
            // User canceled cleanly; defer cleans staging directory
        } catch {
            self.errorAlertItem = error
        }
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
        let removed = wallpapers.remove(at: idx)
        thumbnailCache.removeValue(forKey: id)

        // Normalize preferredOrder for remaining wallpapers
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
        // Wait for any in-flight sync so writes are strictly serialized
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
        try await WallpaperServiceRestarter.restartWallpaperServices()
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

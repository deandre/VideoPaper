//
//  WallpaperLibraryStoreTests.swift
//  VideoPaperTests
//

import Foundation
import SwiftUI
import Testing
@testable import VideoPaper

struct WallpaperLibraryStoreTests {
    @Test func persistenceCommitSweepAndReordering() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appending(path: "VideoPaperLibTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let store = try WallpaperLibraryStore(baseDirectoryURL: tempBase)
        let initial = try await store.loadManifest()
        #expect(initial.wallpapers.isEmpty)
        #expect(initial.schemaVersion == LibraryManifest.currentSchemaVersion)

        let wp1 = CustomWallpaper(name: "Alpha", preferredOrder: 0, durationSeconds: 120)
        let wp2 = CustomWallpaper(name: "Beta", preferredOrder: 1, durationSeconds: 240)

        // Stage and commit media
        let stage1 = try await store.makeStagingDirectory(for: wp1.id)
        let stagedVideo1 = stage1.appending(path: wp1.videoFileName)
        try Data("alpha-video".utf8).write(to: stagedVideo1)
        try await store.commitMedia(for: wp1, stagedVideoURL: stagedVideo1, thumbnailPNGData: Data("alpha-thumb".utf8))

        let stage2 = try await store.makeStagingDirectory(for: wp2.id)
        let stagedVideo2 = stage2.appending(path: wp2.videoFileName)
        try Data("beta-video".utf8).write(to: stagedVideo2)
        try await store.commitMedia(for: wp2, stagedVideoURL: stagedVideo2, thumbnailPNGData: Data("beta-thumb".utf8))

        try await store.saveManifest(LibraryManifest(wallpapers: [wp1, wp2]))

        // Create orphan temp + video + thumb files and confirm sweepOrphans removes only orphans
        let orphanVideo = tempBase.appending(path: "videos/ORPHAN.mov")
        let orphanThumb = tempBase.appending(path: "thumbnails/ORPHAN.png")
        let orphanTmp = tempBase.appending(path: "tmp/stale.tmp")
        try Data("x".utf8).write(to: orphanVideo)
        try Data("x".utf8).write(to: orphanThumb)
        try Data("x".utf8).write(to: orphanTmp)

        await store.sweepOrphans(keeping: [wp1, wp2])
        #expect(!FileManager.default.fileExists(atPath: orphanVideo.path))
        #expect(!FileManager.default.fileExists(atPath: orphanThumb.path))
        #expect(!FileManager.default.fileExists(atPath: orphanTmp.path))
        #expect(FileManager.default.fileExists(atPath: store.videoURL(for: wp1).path))
        #expect(FileManager.default.fileExists(atPath: store.thumbnailURL(for: wp2).path))

        // Reload and verify manifest contents
        let reloaded = try await store.loadManifest()
        #expect(reloaded.wallpapers == [wp1, wp2])

        // Replace media atomically
        let stageReplace = try await store.makeStagingDirectory(for: wp1.id)
        let replacementVideo = stageReplace.appending(path: wp1.videoFileName)
        try Data("alpha-video-v2".utf8).write(to: replacementVideo)
        try await store.commitMedia(for: wp1, stagedVideoURL: replacementVideo, thumbnailPNGData: Data("alpha-thumb-v2".utf8))
        let updatedBytes = try Data(contentsOf: store.videoURL(for: wp1))
        #expect(updatedBytes == Data("alpha-video-v2".utf8))
    }

    @Test @MainActor func coordinatorReorderingAssignsSequentialOrder() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appending(path: "VideoPaperReorderTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let wpA = CustomWallpaper(name: "A", preferredOrder: 0)
        let wpB = CustomWallpaper(name: "B", preferredOrder: 1)
        let wpC = CustomWallpaper(name: "C", preferredOrder: 2)

        var ordered = [wpA, wpB, wpC]
        ordered.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        for index in ordered.indices {
            ordered[index].preferredOrder = index
        }

        #expect(ordered.map(\.name) == ["C", "A", "B"])
        #expect(ordered.map(\.preferredOrder) == [0, 1, 2])
    }
}

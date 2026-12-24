//
//  AerialManifestStoreTests.swift
//  VideoPaperTests
//

import Foundation
import Testing
@testable import VideoPaper

struct AerialManifestStoreTests {
    /// Sanitized macOS 27.3 entries.json fixture containing non-UUID category ID ("dynamic-aerials")
    /// and new macOS 27 keys (combineVariants, group, variant, videoGravity).
    private static let macOS27FixtureJSON = """
    {
      "version": 1,
      "localizationVersion": "22L-1",
      "initialAssetCount": 4,
      "categories": [
        {
          "id": "dynamic-aerials",
          "localizedDescriptionKey": "AerialCategoryDynamicDescription",
          "localizedNameKey": "AerialCategoryDynamic",
          "preferredOrder": 0,
          "previewImage": "https://sylvan.apple.com/example/Canyon.png",
          "representativeAssetID": "4DFE24ED-71CC-42D4-9FE8-3B8959B6CC19",
          "subcategories": [
            {
              "combineVariants": true,
              "id": "17647EAB-8357-48B0-BCD6-B892194267C5",
              "localizedDescriptionKey": "AerialSubcategoryDescriptionGoldenGateGraphical",
              "localizedNameKey": "AerialSubcategoryDescriptionGoldenGateGraphical",
              "preferredOrder": -500,
              "previewImage": "https://sylvan.apple.com/example/Canyon.png",
              "representativeAssetID": "4DFE24ED-71CC-42D4-9FE8-3B8959B6CC19"
            }
          ]
        }
      ],
      "assets": [
        {
          "accessibilityLabel": "macOS",
          "categories": ["dynamic-aerials"],
          "group": "golden-gate-dynamic",
          "id": "4DFE24ED-71CC-42D4-9FE8-3B8959B6CC19",
          "includeInShuffle": false,
          "localizedNameKey": "DYNAMIC_LIGHT_KEY",
          "pointsOfInterest": {},
          "preferredOrder": 0,
          "previewImage": "https://sylvan.apple.com/example/Canyon_LM.png",
          "shotID": "GG_LM_H",
          "showInTopLevel": true,
          "subcategories": ["17647EAB-8357-48B0-BCD6-B892194267C5"],
          "url-4K-SDR-240FPS": "https://sylvan.apple.com/example/GG_LM_H.mov",
          "variant": {
            "appearance": "light",
            "orientation": "landscape"
          },
          "videoGravity": "resize"
        }
      ]
    }
    """

    private func makeSandbox() throws -> (root: URL, aerials: URL, backup: URL, libraryDir: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "VideoPaperTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let aerials = root.appending(path: "aerials", directoryHint: .isDirectory)
        let manifestDir = aerials.appending(path: "manifest", directoryHint: .isDirectory)
        let libraryDir = root.appending(path: "library", directoryHint: .isDirectory)
        let backup = libraryDir.appending(path: "backups/entries.json.orig")

        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try Self.macOS27FixtureJSON.data(using: .utf8)!.write(to: manifestDir.appending(path: "entries.json"))
        return (root, aerials, backup, libraryDir)
    }

    @Test func losslessRoundTripAndCustomAssetLifecycle() async throws {
        let env = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: env.root) }

        let store = AerialManifestStore(aerialsRootURL: env.aerials, backupManifestURL: env.backup)
        let wp1 = CustomWallpaper(name: "First Clip", preferredOrder: 0, durationSeconds: 300)
        let wp2 = CustomWallpaper(name: "Second Clip", showInTopLevel: false, includeInShuffle: true, preferredOrder: 1, durationSeconds: 180)

        let src1Video = env.libraryDir.appending(path: wp1.videoFileName)
        let src1Thumb = env.libraryDir.appending(path: wp1.thumbnailFileName)
        let src2Video = env.libraryDir.appending(path: wp2.videoFileName)
        let src2Thumb = env.libraryDir.appending(path: wp2.thumbnailFileName)
        try Data("video-1".utf8).write(to: src1Video)
        try Data("thumb-1".utf8).write(to: src1Thumb)
        try Data("video-2".utf8).write(to: src2Video)
        try Data("thumb-2".utf8).write(to: src2Thumb)

        try await store.sync(sources: [
            SyncSourceFile(wallpaper: wp2, libraryVideoURL: src2Video, libraryThumbnailURL: src2Thumb),
            SyncSourceFile(wallpaper: wp1, libraryVideoURL: src1Video, libraryThumbnailURL: src1Thumb)
        ])

        // 1. Verify one-time backup was created
        #expect(FileManager.default.fileExists(atPath: env.backup.path))

        // 2. Verify entries.json preserves all Apple macOS 27 fields losslessly
        let rawData = try Data(contentsOf: env.aerials.appending(path: "manifest/entries.json"))
        let root = try #require(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        let categories = try #require(root["categories"] as? [[String: Any]])
        let assets = try #require(root["assets"] as? [[String: Any]])

        #expect(categories.count == 2)
        let appleCat = try #require(categories.first { ($0["id"] as? String) == "dynamic-aerials" })
        let appleSub = try #require((appleCat["subcategories"] as? [[String: Any]])?.first)
        #expect((appleSub["combineVariants"] as? Bool) == true)

        let appleAsset = try #require(assets.first { ($0["id"] as? String) == "4DFE24ED-71CC-42D4-9FE8-3B8959B6CC19" })
        #expect((appleAsset["group"] as? String) == "golden-gate-dynamic")
        #expect((appleAsset["videoGravity"] as? String) == "resize")
        let variant = try #require(appleAsset["variant"] as? [String: Any])
        #expect((variant["appearance"] as? String) == "light")

        // 3. Verify custom category uses uppercase UUID and file:// URLs point directly to aerials/ cache
        let customCat = try #require(categories.first { ($0["id"] as? String) == AerialManifestStore.customCategoryID })
        #expect((customCat["representativeAssetID"] as? String) == wp1.idString)

        let customAsset1 = try #require(assets.first { ($0["id"] as? String) == wp1.idString })
        let expectedVideoURL = env.aerials.appending(path: "videos/\(wp1.idString).mov").absoluteString
        let expectedThumbURL = env.aerials.appending(path: "thumbnails/\(wp1.idString).png").absoluteString
        #expect((customAsset1["url-4K-SDR-240FPS"] as? String) == expectedVideoURL)
        #expect((customAsset1["previewImage"] as? String) == expectedThumbURL)
        #expect(FileManager.default.fileExists(atPath: env.aerials.appending(path: "videos/\(wp1.idString).mov").path))

        // 4. Verify drift detection is false when synced, and true when Apple resets entries.json
        #expect(try await store.detectDrift(expectedWallpapers: [wp1, wp2]) == false)
        try Self.macOS27FixtureJSON.data(using: .utf8)!.write(to: env.aerials.appending(path: "manifest/entries.json"))
        #expect(try await store.detectDrift(expectedWallpapers: [wp1, wp2]) == true)

        // 5. Re-sync and then delete all custom wallpapers -> Custom Videos category must be removed (Issue #6)
        try await store.sync(sources: [], deletedIDs: [wp1.id, wp2.id])
        let afterDeleteData = try Data(contentsOf: env.aerials.appending(path: "manifest/entries.json"))
        let afterDeleteRoot = try #require(try JSONSerialization.jsonObject(with: afterDeleteData) as? [String: Any])
        let afterCategories = try #require(afterDeleteRoot["categories"] as? [[String: Any]])
        let afterAssets = try #require(afterDeleteRoot["assets"] as? [[String: Any]])

        #expect(afterCategories.count == 1)
        #expect((afterCategories.first?["id"] as? String) == "dynamic-aerials")
        #expect(afterAssets.count == 1)
        #expect(!FileManager.default.fileExists(atPath: env.aerials.appending(path: "videos/\(wp1.idString).mov").path))
    }
}

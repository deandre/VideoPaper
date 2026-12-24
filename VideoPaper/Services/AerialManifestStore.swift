//
//  AerialManifestStore.swift
//  VideoPaper
//

import Foundation

enum AerialManifestError: LocalizedError, Sendable {
    case manifestNotFound(URL)
    case invalidManifestStructure(String)
    case missingSourceMedia(URL)

    var errorDescription: String? {
        switch self {
        case .manifestNotFound(let url):
            return "macOS wallpaper manifest was not found at \(url.path). Open System Settings > Wallpaper once to initialize it."
        case .invalidManifestStructure(let detail):
            return "Could not parse macOS wallpaper manifest: \(detail)"
        case .missingSourceMedia(let url):
            return "Library media file is missing at \(url.path)."
        }
    }
}

struct SyncSourceFile: Sendable {
    let wallpaper: CustomWallpaper
    let libraryVideoURL: URL
    let libraryThumbnailURL: URL
}

actor AerialManifestStore {
    /// Deterministic uppercase UUIDs for VideoPaper's Custom Videos category & subcategory.
    static let customCategoryID = "8F4E2D1C-9B7A-4C6D-8E5F-1A2B3C4D5E6F"
    static let customSubcategoryID = "9A5F3E2D-0C8B-4D7E-9F6A-2B3C4D5E6F70"
    static let customCategoryName = "Custom Videos"

    static let aerialDefaultsSuite = "com.apple.wallpaper.aerial"
    static let forceLocalKey = "AerialManifestForceLocal"
    static let localPathOverrideKey = "AerialManifestLocalPathOverride"
    static let bundledManifestURL = URL(fileURLWithPath: "/System/Library/ExtensionKit/Extensions/WallpaperAerialsExtension.appex/Contents/Resources/entries.json")

    let aerialsRootURL: URL
    let backupManifestURL: URL?
    let manageSystemDefaults: Bool

    var manifestURL: URL {
        aerialsRootURL.appending(path: "manifest/entries.json")
    }

    var videosFolderURL: URL {
        aerialsRootURL.appending(path: "videos", directoryHint: .isDirectory)
    }

    var thumbnailsFolderURL: URL {
        aerialsRootURL.appending(path: "thumbnails", directoryHint: .isDirectory)
    }

    init(
        aerialsRootURL: URL? = nil,
        backupManifestURL: URL? = nil,
        manageSystemDefaults: Bool? = nil
    ) {
        if let aerialsRootURL {
            self.aerialsRootURL = aerialsRootURL
            self.manageSystemDefaults = manageSystemDefaults ?? false
        } else {
            self.aerialsRootURL = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/com.apple.wallpaper/aerials", directoryHint: .isDirectory)
            self.manageSystemDefaults = manageSystemDefaults ?? true
        }
        self.backupManifestURL = backupManifestURL
    }

    func manifestExists() -> Bool {
        FileManager.default.fileExists(atPath: manifestURL.path)
    }

    /// Checks whether `entries.json` is missing any expected custom wallpapers (e.g. after a macOS update).
    func detectDrift(expectedWallpapers: [CustomWallpaper]) throws -> Bool {
        guard !expectedWallpapers.isEmpty else { return false }
        let root = try readRawManifest()
        guard let assets = root["assets"] as? [[String: Any]] else { return true }
        let existingAssetIDs = Set(assets.compactMap { $0["id"] as? String })

        let expectedIDs = Set(expectedWallpapers.map(\.idString))
        if !expectedIDs.isSubset(of: existingAssetIDs) {
            return true
        }

        let categories = (root["categories"] as? [[String: Any]]) ?? []
        let hasCategory = categories.contains { ($0["id"] as? String) == Self.customCategoryID }
        if !hasCategory {
            return true
        }

        // Also check that cached media files exist
        let fm = FileManager.default
        for wp in expectedWallpapers {
            if !fm.fileExists(atPath: videosFolderURL.appending(path: wp.videoFileName).path) {
                return true
            }
            if !fm.fileExists(atPath: thumbnailsFolderURL.appending(path: wp.thumbnailFileName).path) {
                return true
            }
        }

        if manageSystemDefaults {
            let defaults = UserDefaults(suiteName: Self.aerialDefaultsSuite)
            let forceLocal = defaults?.bool(forKey: Self.forceLocalKey) ?? false
            let overridePath = defaults?.string(forKey: Self.localPathOverrideKey)
            if !forceLocal || overridePath != manifestURL.path {
                return true
            }
        }

        return false
    }

    /// Synchronizes all custom wallpapers into `aerials/videos/`, `aerials/thumbnails/`, and `manifest/entries.json`
    /// while preserving all Apple built-in categories, assets, and unknown macOS 27+ keys losslessly.
    func sync(
        sources: [SyncSourceFile],
        deletedIDs: [UUID] = [],
        forceMediaIDs: Set<UUID> = []
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: videosFolderURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: thumbnailsFolderURL, withIntermediateDirectories: true)

        var root = try readRawManifest()
        try createOneTimeBackupIfNeeded()

        // 1. Sync media files for all active custom wallpapers
        let sortedSources = sources.sorted { $0.wallpaper.preferredOrder < $1.wallpaper.preferredOrder }
        for src in sortedSources {
            let force = forceMediaIDs.contains(src.wallpaper.id)
            let destVideo = videosFolderURL.appending(path: src.wallpaper.videoFileName)
            let destThumb = thumbnailsFolderURL.appending(path: src.wallpaper.thumbnailFileName)
            try syncFileIfNeeded(from: src.libraryVideoURL, to: destVideo, force: force)
            try syncFileIfNeeded(from: src.libraryThumbnailURL, to: destThumb, force: force)
        }

        // 2. Remove deleted wallpaper cache files
        for id in deletedIDs {
            let idStr = id.uuidString.uppercased()
            try? fm.removeItem(at: videosFolderURL.appending(path: "\(idStr).mov"))
            try? fm.removeItem(at: thumbnailsFolderURL.appending(path: "\(idStr).png"))
        }

        // 3. Patch `categories` and `assets` losslessly
        guard var categories = root["categories"] as? [[String: Any]],
              var assets = root["assets"] as? [[String: Any]] else {
            throw AerialManifestError.invalidManifestStructure("Missing top-level 'categories' or 'assets' arrays.")
        }

        // Identify any existing VideoPaper-managed category IDs (our constant ID or legacy "Custom Videos" category)
        var managedCategoryIDs: Set<String> = [Self.customCategoryID]
        for cat in categories {
            if let id = cat["id"] as? String,
               let name = cat["localizedNameKey"] as? String,
               id == Self.customCategoryID || name.lowercased() == Self.customCategoryName.lowercased() {
                managedCategoryIDs.insert(id)
            }
        }

        // Remove previous managed category entries and assets belonging to them (preserving all Apple entries untouched)
        categories.removeAll { cat in
            guard let id = cat["id"] as? String else { return false }
            return managedCategoryIDs.contains(id)
        }
        assets.removeAll { asset in
            if let assetCats = asset["categories"] as? [String],
               assetCats.contains(where: { managedCategoryIDs.contains($0) }) {
                return true
            }
            return false
        }

        // Only insert Custom Videos category & assets when at least one custom wallpaper exists (fixes Issue #6)
        if let firstWallpaper = sortedSources.first?.wallpaper {
            let firstThumbURL = thumbnailsFolderURL
                .appending(path: firstWallpaper.thumbnailFileName)
                .absoluteString

            let subcategoryDict: [String: Any] = [
                "id": Self.customSubcategoryID,
                "localizedNameKey": Self.customCategoryName,
                "localizedDescriptionKey": Self.customCategoryName,
                "previewImage": firstThumbURL,
                "preferredOrder": 0,
                "representativeAssetID": firstWallpaper.idString
            ]

            let categoryDict: [String: Any] = [
                "id": Self.customCategoryID,
                "localizedNameKey": Self.customCategoryName,
                "localizedDescriptionKey": Self.customCategoryName,
                "previewImage": firstThumbURL,
                "preferredOrder": -1,
                "representativeAssetID": firstWallpaper.idString,
                "subcategories": [subcategoryDict]
            ]

            categories.append(categoryDict)

            for (index, src) in sortedSources.enumerated() {
                let wp = src.wallpaper
                let cachedVideoURL = videosFolderURL.appending(path: wp.videoFileName).absoluteString
                let cachedThumbURL = thumbnailsFolderURL.appending(path: wp.thumbnailFileName).absoluteString

                let assetDict: [String: Any] = [
                    "id": wp.idString,
                    "shotID": wp.idString,
                    "localizedNameKey": wp.name,
                    "accessibilityLabel": wp.name,
                    "previewImage": cachedThumbURL,
                    "url-4K-SDR-240FPS": cachedVideoURL,
                    "pointsOfInterest": [String: String](),
                    "showInTopLevel": wp.showInTopLevel,
                    "includeInShuffle": wp.includeInShuffle,
                    "preferredOrder": index,
                    "categories": [Self.customCategoryID],
                    "subcategories": [Self.customSubcategoryID]
                ]
                assets.append(assetDict)
            }
        }

        root["categories"] = categories
        root["assets"] = assets

        // 4. Write entries.json atomically
        let jsonData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try jsonData.write(to: manifestURL, options: .atomic)

        // 5. Point macOS 27+ WallpaperAerialsExtension at our local manifest when custom wallpapers exist
        //    (otherwise it falls back to its bundled read-only Resources/entries.json whenever Apple's CDN returns 404).
        if manageSystemDefaults {
            updateSystemAerialDefaults(hasCustomWallpapers: !sortedSources.isEmpty)
        }
    }

    private func updateSystemAerialDefaults(hasCustomWallpapers: Bool) {
        guard let defaults = UserDefaults(suiteName: Self.aerialDefaultsSuite) else { return }
        if hasCustomWallpapers {
            defaults.set(true, forKey: Self.forceLocalKey)
            defaults.set(manifestURL.path, forKey: Self.localPathOverrideKey)
        } else {
            defaults.removeObject(forKey: Self.forceLocalKey)
            defaults.removeObject(forKey: Self.localPathOverrideKey)
        }
        defaults.synchronize()
    }

    private func readRawManifest() throws -> [String: Any] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: manifestURL.path),
           manageSystemDefaults,
           fm.fileExists(atPath: Self.bundledManifestURL.path) {
            try fm.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: Self.bundledManifestURL, to: manifestURL)
        }
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw AerialManifestError.manifestNotFound(manifestURL)
        }
        let data = try Data(contentsOf: manifestURL)
        guard let object = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw AerialManifestError.invalidManifestStructure("Root JSON object is not a dictionary.")
        }
        return object
    }

    private func createOneTimeBackupIfNeeded() throws {
        guard let backupManifestURL else { return }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: backupManifestURL.path),
              fm.fileExists(atPath: manifestURL.path) else {
            return
        }
        try fm.createDirectory(at: backupManifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: manifestURL, to: backupManifestURL)
    }

    private func syncFileIfNeeded(from sourceURL: URL, to destURL: URL, force: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw AerialManifestError.missingSourceMedia(sourceURL)
        }

        if !force, fm.fileExists(atPath: destURL.path) {
            let srcAttrs = try fm.attributesOfItem(atPath: sourceURL.path)
            let dstAttrs = try fm.attributesOfItem(atPath: destURL.path)
            let srcSize = srcAttrs[.size] as? NSNumber
            let dstSize = dstAttrs[.size] as? NSNumber
            let srcDate = srcAttrs[.modificationDate] as? Date
            let dstDate = dstAttrs[.modificationDate] as? Date
            if let srcSize, let dstSize, srcSize == dstSize,
               let srcDate, let dstDate, dstDate >= srcDate {
                return
            }
        }

        // Copy to a sibling temp file first, then atomically replace so WallpaperAgent never reads a partial file.
        let tempDest = destURL.deletingLastPathComponent()
            .appending(path: ".\(destURL.lastPathComponent).tmp-\(UUID().uuidString.prefix(8))")
        try? fm.removeItem(at: tempDest)
        do {
            try fm.copyItem(at: sourceURL, to: tempDest)
            if fm.fileExists(atPath: destURL.path) {
                _ = try fm.replaceItemAt(destURL, withItemAt: tempDest, backupItemName: nil, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: tempDest, to: destURL)
            }
        } catch {
            try? fm.removeItem(at: tempDest)
            throw error
        }
    }
}

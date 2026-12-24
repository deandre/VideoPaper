//
//  WallpaperLibraryStore.swift
//  VideoPaper
//

import Foundation

enum WallpaperLibraryError: LocalizedError, Sendable {
    case missingAppSupportDirectory
    case mediaFileNotFound(URL)

    var errorDescription: String? {
        switch self {
        case .missingAppSupportDirectory:
            return "Could not resolve Application Support directory for VideoPaper."
        case .mediaFileNotFound(let url):
            return "Expected media file was not found at \(url.path)."
        }
    }
}

actor WallpaperLibraryStore {
    let baseDirectoryURL: URL

    var manifestURL: URL { baseDirectoryURL.appending(path: "library.json") }
    var videosDirectoryURL: URL { baseDirectoryURL.appending(path: "videos", directoryHint: .isDirectory) }
    var thumbnailsDirectoryURL: URL { baseDirectoryURL.appending(path: "thumbnails", directoryHint: .isDirectory) }
    var sourcesDirectoryURL: URL { baseDirectoryURL.appending(path: "sources", directoryHint: .isDirectory) }
    var tempDirectoryURL: URL { baseDirectoryURL.appending(path: "tmp", directoryHint: .isDirectory) }
    var backupsDirectoryURL: URL { baseDirectoryURL.appending(path: "backups", directoryHint: .isDirectory) }

    init(baseDirectoryURL: URL? = nil) throws {
        if let baseDirectoryURL {
            self.baseDirectoryURL = baseDirectoryURL
        } else {
            self.baseDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "VideoPaper", directoryHint: .isDirectory)
        }
        try Self.ensureDirectories(at: self.baseDirectoryURL)
    }

    private static func ensureDirectories(at base: URL) throws {
        let fm = FileManager.default
        for sub in ["videos", "thumbnails", "sources", "tmp", "backups"] {
            try fm.createDirectory(at: base.appending(path: sub, directoryHint: .isDirectory), withIntermediateDirectories: true)
        }
    }

    nonisolated func videoURL(for wallpaper: CustomWallpaper) -> URL {
        baseDirectoryURL
            .appending(path: "videos", directoryHint: .isDirectory)
            .appending(path: wallpaper.videoFileName)
    }

    nonisolated func thumbnailURL(for wallpaper: CustomWallpaper) -> URL {
        baseDirectoryURL
            .appending(path: "thumbnails", directoryHint: .isDirectory)
            .appending(path: wallpaper.thumbnailFileName)
    }

    nonisolated func backupManifestURL() -> URL {
        baseDirectoryURL
            .appending(path: "backups", directoryHint: .isDirectory)
            .appending(path: "entries.json.orig")
    }

    func makeStagingDirectory(for id: UUID) throws -> URL {
        try Self.ensureDirectories(at: baseDirectoryURL)
        let dir = tempDirectoryURL.appending(path: "\(id.uuidString.uppercased())-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func removeItemIfExists(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    func loadManifest() throws -> LibraryManifest {
        try Self.ensureDirectories(at: baseDirectoryURL)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            return LibraryManifest()
        }
        let data = try Data(contentsOf: manifestURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(LibraryManifest.self, from: data)
    }

    func saveManifest(_ manifest: LibraryManifest) throws {
        try Self.ensureDirectories(at: baseDirectoryURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
    }

    /// Atomically moves staged video and thumbnail files into canonical library locations.
    func commitMedia(
        for wallpaper: CustomWallpaper,
        stagedVideoURL: URL,
        thumbnailPNGData: Data
    ) throws {
        try Self.ensureDirectories(at: baseDirectoryURL)
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedVideoURL.path) else {
            throw WallpaperLibraryError.mediaFileNotFound(stagedVideoURL)
        }

        let targetVideoURL = videoURL(for: wallpaper)
        let targetThumbURL = thumbnailURL(for: wallpaper)

        if fm.fileExists(atPath: targetVideoURL.path) {
            _ = try fm.replaceItemAt(targetVideoURL, withItemAt: stagedVideoURL, backupItemName: nil, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: stagedVideoURL, to: targetVideoURL)
        }

        try thumbnailPNGData.write(to: targetThumbURL, options: .atomic)
    }

    func saveThumbnail(_ pngData: Data, for wallpaper: CustomWallpaper) throws {
        try Self.ensureDirectories(at: baseDirectoryURL)
        try pngData.write(to: thumbnailURL(for: wallpaper), options: .atomic)
    }

    /// Saves a downloaded source clip (e.g. from YouTube) into `~/VideoPaper/sources/` with a sanitized filename.
    /// Overwrites an existing file for the same videoID so re-trimming doesn't create duplicates.
    @discardableResult
    func saveSourceFile(from stagedURL: URL, title: String, videoID: String) throws -> URL {
        try Self.ensureDirectories(at: baseDirectoryURL)
        let fm = FileManager.default
        let ext = stagedURL.pathExtension.isEmpty ? "mp4" : stagedURL.pathExtension.lowercased()
        let sanitizedTitle = Self.sanitizeFilename(title)
        let sanitizedID = Self.sanitizeFilename(videoID)
        let filename = "\(sanitizedTitle) [\(sanitizedID)].\(ext)"
        let destURL = sourcesDirectoryURL.appending(path: filename)
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.copyItem(at: stagedURL, to: destURL)
        return destURL
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.controlCharacters)
            .union(.newlines)
        let cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let collapsed = cleaned.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if collapsed.isEmpty { return "video" }
        return String(collapsed.prefix(80))
    }

    func deleteMedia(for wallpaper: CustomWallpaper) {
        let fm = FileManager.default
        try? fm.removeItem(at: videoURL(for: wallpaper))
        try? fm.removeItem(at: thumbnailURL(for: wallpaper))
    }

    /// Sweeps abandoned temp files and unreferenced media files on startup.
    func sweepOrphans(keeping wallpapers: [CustomWallpaper]) {
        let fm = FileManager.default

        if let tmpItems = try? fm.contentsOfDirectory(at: tempDirectoryURL, includingPropertiesForKeys: nil) {
            for item in tmpItems {
                try? fm.removeItem(at: item)
            }
        }

        let validVideos = Set(wallpapers.map(\.videoFileName))
        if let videoItems = try? fm.contentsOfDirectory(at: videosDirectoryURL, includingPropertiesForKeys: nil) {
            for item in videoItems where !validVideos.contains(item.lastPathComponent) {
                try? fm.removeItem(at: item)
            }
        }

        let validThumbs = Set(wallpapers.map(\.thumbnailFileName))
        if let thumbItems = try? fm.contentsOfDirectory(at: thumbnailsDirectoryURL, includingPropertiesForKeys: nil) {
            for item in thumbItems where !validThumbs.contains(item.lastPathComponent) {
                try? fm.removeItem(at: item)
            }
        }
    }
}

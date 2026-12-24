//
//  YouTubeDownloadService.swift
//  VideoPaper
//

import Foundation
import AVFoundation
import CoreMedia
import os

enum YouTubeQualityPreset: Int, CaseIterable, Identifiable, Sendable {
    case p1080 = 1080
    case p1440 = 1440
    case p2160 = 2160

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .p1080: "1080p"
        case .p1440: "1440p"
        case .p2160: "4K (2160p)"
        }
    }
}

struct YouTubeVideoMetadata: Sendable, Equatable {
    let id: String
    let title: String
    let durationSeconds: Double
    let thumbnailURL: URL?
    let maxAvailableHeight: Int?
    let heatmap: [HeatmapPoint]
    let storyboard: StoryboardSpec?

    init(
        id: String,
        title: String,
        durationSeconds: Double,
        thumbnailURL: URL?,
        maxAvailableHeight: Int?,
        heatmap: [HeatmapPoint] = [],
        storyboard: StoryboardSpec? = nil
    ) {
        self.id = id
        self.title = title
        self.durationSeconds = durationSeconds
        self.thumbnailURL = thumbnailURL
        self.maxAvailableHeight = maxAvailableHeight
        self.heatmap = heatmap
        self.storyboard = storyboard
    }
}

struct NormalizedVideo: Sendable {
    let url: URL
    let wasPreTrimmed: Bool
}

enum YouTubeDownloadError: LocalizedError, Sendable, Equatable {
    case ytDlpNotInstalled
    case ffmpegNotInstalled
    case invalidURL
    case livestreamNotSupported
    case invalidTimestamp(String)
    case invalidTrimRange
    case videoUnavailable(String)
    case processFailed(String)
    case outputFileNotFound

    var errorDescription: String? {
        switch self {
        case .ytDlpNotInstalled:
            return "yt-dlp is not installed. Run `brew install yt-dlp` in Terminal, then click Check Again."
        case .ffmpegNotInstalled:
            return "ffmpeg is required to normalize 1440p/4K VP9/AV1 YouTube videos. Run `brew install ffmpeg`."
        case .invalidURL:
            return "Please enter a valid YouTube link (youtube.com or youtu.be)."
        case .livestreamNotSupported:
            return "Livestreams and upcoming premieres cannot be imported as wallpapers."
        case .invalidTimestamp(let raw):
            return "Invalid timestamp \"\(raw)\". Use mm:ss or hh:mm:ss (e.g. 0:15 or 1:30)."
        case .invalidTrimRange:
            return "Trim end time must be at least 0.5 seconds after start time."
        case .videoUnavailable(let reason):
            return reason
        case .processFailed(let detail):
            return "YouTube download failed: \(detail)"
        case .outputFileNotFound:
            return "yt-dlp completed but no downloaded video file was found."
        }
    }
}

enum YouTubeCookieSource: Sendable, Codable, Equatable, Hashable {
    case none
    case browser(String)
    case cookiesFile(String)

    struct BrowserDescriptor: Sendable {
        let id: String
        let label: String
        let appSupportRelativePath: String?
        let appBundlePaths: [String]
    }

    static let supportedBrowserDescriptors: [BrowserDescriptor] = [
        BrowserDescriptor(
            id: "safari",
            label: "Safari",
            appSupportRelativePath: nil,
            appBundlePaths: ["/Applications/Safari.app", "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"]
        ),
        BrowserDescriptor(
            id: "chrome",
            label: "Google Chrome",
            appSupportRelativePath: "Library/Application Support/Google/Chrome",
            appBundlePaths: ["/Applications/Google Chrome.app"]
        ),
        BrowserDescriptor(
            id: "brave",
            label: "Brave",
            appSupportRelativePath: "Library/Application Support/BraveSoftware/Brave-Browser",
            appBundlePaths: ["/Applications/Brave Browser.app"]
        ),
        BrowserDescriptor(
            id: "firefox",
            label: "Firefox",
            appSupportRelativePath: "Library/Application Support/Firefox/Profiles",
            appBundlePaths: ["/Applications/Firefox.app"]
        ),
        BrowserDescriptor(
            id: "edge",
            label: "Microsoft Edge",
            appSupportRelativePath: "Library/Application Support/Microsoft Edge",
            appBundlePaths: ["/Applications/Microsoft Edge.app"]
        ),
        BrowserDescriptor(
            id: "vivaldi",
            label: "Vivaldi",
            appSupportRelativePath: "Library/Application Support/Vivaldi",
            appBundlePaths: ["/Applications/Vivaldi.app"]
        )
    ]

    static func discoverInstalledBrowsers(
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        heliumRootURL: URL? = nil,
        checkApplicationsFolder: Bool = true
    ) -> [(id: String, label: String)] {
        let fm = FileManager.default
        var result: [(id: String, label: String)] = []

        // 1. Auto-discover Helium Chromium profiles (e.g. "Helium (Personal)", "Helium (Work)")
        let resolvedHeliumRoot = heliumRootURL ?? homeDirectoryURL
            .appending(path: "Library/Application Support/net.imput.helium", directoryHint: .isDirectory)
        let localStateURL = resolvedHeliumRoot.appending(path: "Local State")
        if let data = try? Data(contentsOf: localStateURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let profile = root["profile"] as? [String: Any],
           let infoCache = profile["info_cache"] as? [String: [String: Any]] {
            let discovered = infoCache.compactMap { folder, meta -> (id: String, label: String)? in
                let profileDir = resolvedHeliumRoot.appending(path: folder)
                guard fm.fileExists(atPath: profileDir.appending(path: "Cookies").path) else {
                    return nil
                }
                let displayName = (meta["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = (displayName?.isEmpty == false) ? "Helium (\(displayName!))" : "Helium (\(folder))"
                return (id: "helium:\(profileDir.path)", label: label)
            }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
            result.append(contentsOf: discovered)
        }

        // 2. Include only standard yt-dlp browsers that are actually installed on this Mac
        for browser in supportedBrowserDescriptors {
            let hasProfileDir = browser.appSupportRelativePath.map {
                fm.fileExists(atPath: homeDirectoryURL.appending(path: $0).path)
            } ?? false
            let hasAppBundle = checkApplicationsFolder && browser.appBundlePaths.contains {
                fm.fileExists(atPath: $0)
            }
            if hasProfileDir || hasAppBundle {
                result.append((id: browser.id, label: browser.label))
            }
        }

        return result
    }

    var ytDlpArguments: [String] {
        switch self {
        case .none:
            return []
        case .browser(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : ["--cookies-from-browser", trimmed]
        case .cookiesFile(let path):
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : ["--cookies", trimmed]
        }
    }
}

final class YouTubeCookieSettingsStore {
    private static let key = "com.deandre.VideoPaper.youtubeCookieSource"
    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func load() -> YouTubeCookieSource {
        if let data = userDefaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode(YouTubeCookieSource.self, from: data) {
            if case .browser(let spec) = decoded,
               spec.hasPrefix("chromium:"),
               spec.contains("net.imput.helium") {
                let migrated = YouTubeCookieSource.browser("helium:" + spec.dropFirst("chromium:".count))
                save(migrated)
                return migrated
            }
            return decoded
        }
        let defaultCookiesPath = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "VideoPaper/cookies.txt").path
        if FileManager.default.fileExists(atPath: defaultCookiesPath) {
            return .cookiesFile(defaultCookiesPath)
        }
        return .none
    }

    func save(_ source: YouTubeCookieSource) {
        if let data = try? JSONEncoder().encode(source) {
            userDefaults.set(data, forKey: Self.key)
        }
    }
}

protocol YouTubeDownloading: Sendable {
    func locateYtDlp() -> URL?
    func locateFFmpeg() -> URL?
    func fetchMetadata(for url: URL, cookieSource: YouTubeCookieSource) async throws -> YouTubeVideoMetadata
    func download(
        url: URL,
        maxHeight: Int,
        cookieSource: YouTubeCookieSource,
        outputDirectory: URL,
        onProgress: (@Sendable (Double?) -> Void)?
    ) async throws -> URL
    func normalizeIfNeeded(
        inputURL: URL,
        trimRange: CMTimeRange?,
        outputDirectory: URL
    ) async throws -> NormalizedVideo
}

struct YouTubeDownloadService: YouTubeDownloading, Sendable {
    private static let allowedHosts: Set<String> = [
        "youtube.com",
        "www.youtube.com",
        "m.youtube.com",
        "music.youtube.com",
        "youtu.be",
        "www.youtu.be"
    ]

    let ytDlpOverrideURL: URL?
    let ffmpegOverrideURL: URL?

    init(ytDlpOverrideURL: URL? = nil, ffmpegOverrideURL: URL? = nil) {
        self.ytDlpOverrideURL = ytDlpOverrideURL
        self.ffmpegOverrideURL = ffmpegOverrideURL
    }

    func locateYtDlp() -> URL? {
        if let ytDlpOverrideURL { return ytDlpOverrideURL }
        return Self.locateExecutable(named: "yt-dlp")
    }

    func locateFFmpeg() -> URL? {
        if let ffmpegOverrideURL { return ffmpegOverrideURL }
        return Self.locateExecutable(named: "ffmpeg")
    }

    static func locateExecutable(named name: String) -> URL? {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = "\(dir)/\(name)"
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }

    static func augmentedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let prefix = "/opt/homebrew/bin:/usr/local/bin"
        if !existingPath.contains("/opt/homebrew/bin") {
            env["PATH"] = "\(prefix):\(existingPath)"
        }
        return env
    }

    static func validateYouTubeURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host?.lowercased(),
              allowedHosts.contains(host),
              let url = components.url else {
            throw YouTubeDownloadError.invalidURL
        }
        return url
    }

    static func parseTimestamp(_ raw: String) throws -> Double {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw YouTubeDownloadError.invalidTimestamp(raw)
        }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else {
            throw YouTubeDownloadError.invalidTimestamp(raw)
        }

        var totalSeconds: Double = 0
        for (index, part) in parts.enumerated() {
            guard let value = Double(part), value.isFinite, value >= 0 else {
                throw YouTubeDownloadError.invalidTimestamp(raw)
            }
            if parts.count > 1 && index > 0 && value >= 60 {
                throw YouTubeDownloadError.invalidTimestamp(raw)
            }
            totalSeconds = totalSeconds * 60.0 + value
        }
        return totalSeconds
    }

    static func buildTimeRange(startText: String, endText: String, totalDuration: Double) throws -> CMTimeRange? {
        let startTrimmed = startText.trimmingCharacters(in: .whitespacesAndNewlines)
        let endTrimmed = endText.trimmingCharacters(in: .whitespacesAndNewlines)
        if startTrimmed.isEmpty && endTrimmed.isEmpty {
            return nil
        }

        let startSec = startTrimmed.isEmpty ? 0.0 : try parseTimestamp(startTrimmed)
        let endSec = endTrimmed.isEmpty ? totalDuration : try parseTimestamp(endTrimmed)

        let clampedEnd = min(endSec, totalDuration > 0 ? totalDuration : endSec)
        guard startSec >= 0, clampedEnd - startSec >= 0.5 else {
            throw YouTubeDownloadError.invalidTrimRange
        }

        return CMTimeRange(
            start: CMTime(seconds: startSec, preferredTimescale: 600),
            duration: CMTime(seconds: clampedEnd - startSec, preferredTimescale: 600)
        )
    }

    static func formatSelector(maxHeight: Int) -> String {
        if maxHeight <= 1080 {
            return "bv*[vcodec^=avc1][ext=mp4][height<=\(maxHeight)]/bv*[vcodec^=hvc1][height<=\(maxHeight)]/bv*[height<=\(maxHeight)]/best[ext=mp4][height<=\(maxHeight)]"
        } else {
            return "bv*[height<=\(maxHeight)][vcodec^=hvc1]/bv*[height<=\(maxHeight)][vcodec^=vp9]/bv*[height<=\(maxHeight)][vcodec^=av01]/bv*[height<=\(maxHeight)]/best[height<=\(maxHeight)]"
        }
    }

    static func parseProgressLine(_ line: String) -> Double? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("download:") else { return nil }
        let payload = trimmed.dropFirst("download:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%", with: "")
        guard let percent = Double(payload), percent.isFinite else { return nil }
        return max(0.0, min(1.0, percent / 100.0))
    }

    static func parseMetadataJSON(_ data: Data) throws -> YouTubeVideoMetadata {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YouTubeDownloadError.processFailed("Unexpected metadata response from yt-dlp.")
        }

        let isLive = (obj["is_live"] as? Bool) == true
        let liveStatus = (obj["live_status"] as? String)?.lowercased()
        if isLive || liveStatus == "is_live" || liveStatus == "is_upcoming" {
            throw YouTubeDownloadError.livestreamNotSupported
        }

        let duration = (obj["duration"] as? NSNumber)?.doubleValue ?? 0
        guard duration > 0 else {
            throw YouTubeDownloadError.livestreamNotSupported
        }

        let id = (obj["id"] as? String) ?? UUID().uuidString
        let title = (obj["title"] as? String) ?? "YouTube Video"
        let thumbURL = (obj["thumbnail"] as? String).flatMap(URL.init(string:))

        var maxHeight: Int?
        var bestStoryboard: StoryboardSpec?
        var bestStoryboardScore = -1

        if let formats = obj["formats"] as? [[String: Any]] {
            let videoHeights = formats.compactMap { fmt -> Int? in
                let ext = (fmt["ext"] as? String)?.lowercased()
                let vcodec = (fmt["vcodec"] as? String)?.lowercased()
                let note = (fmt["format_note"] as? String)?.lowercased()
                if ext == "mhtml" || vcodec == "none" || note == "storyboard" {
                    return nil
                }
                return (fmt["height"] as? NSNumber)?.intValue
            }
            maxHeight = videoHeights.max()

            for fmt in formats {
                guard let spec = parseStoryboardFormat(fmt) else { continue }
                let cellsPerSheet = spec.rows * spec.columns
                // Prefer dense 5x5+ sheets (e.g. sb1 160x90) that cover the video in ~3-5 sheets
                // over ultra-sparse 3x3 sheets that require 30+ fetches.
                let densityBonus = (cellsPerSheet >= 25 && spec.width >= 120) ? 10_000 : 0
                let score = densityBonus + spec.width * 10 + cellsPerSheet
                if score > bestStoryboardScore {
                    bestStoryboardScore = score
                    bestStoryboard = spec
                }
            }
        }

        var heatmapPoints: [HeatmapPoint] = []
        if let rawHeatmap = obj["heatmap"] as? [[String: Any]] {
            heatmapPoints = rawHeatmap.compactMap { item in
                guard let start = (item["start_time"] as? NSNumber)?.doubleValue,
                      let end = (item["end_time"] as? NSNumber)?.doubleValue,
                      let val = (item["value"] as? NSNumber)?.doubleValue else {
                    return nil
                }
                return HeatmapPoint(startTime: start, endTime: end, value: val)
            }
        }

        return YouTubeVideoMetadata(
            id: id,
            title: title,
            durationSeconds: duration,
            thumbnailURL: thumbURL,
            maxAvailableHeight: maxHeight,
            heatmap: heatmapPoints,
            storyboard: bestStoryboard
        )
    }

    private static func parseStoryboardFormat(_ fmt: [String: Any]) -> StoryboardSpec? {
        let ext = (fmt["ext"] as? String)?.lowercased()
        let proto = (fmt["protocol"] as? String)?.lowercased()
        let note = (fmt["format_note"] as? String)?.lowercased()
        guard ext == "mhtml" || proto == "mhtml" || note == "storyboard" else { return nil }

        guard let width = (fmt["width"] as? NSNumber)?.intValue, width > 0,
              let height = (fmt["height"] as? NSNumber)?.intValue, height > 0,
              let rows = (fmt["rows"] as? NSNumber)?.intValue, rows > 0,
              let columns = (fmt["columns"] as? NSNumber)?.intValue, columns > 0,
              let rawFragments = fmt["fragments"] as? [[String: Any]], !rawFragments.isEmpty else {
            return nil
        }

        let fps = (fmt["fps"] as? NSNumber)?.doubleValue ?? 0.5
        var cumulativeStart: Double = 0
        var fragments: [StoryboardFragment] = []
        for frag in rawFragments {
            guard let urlStr = frag["url"] as? String, let url = URL(string: urlStr) else { continue }
            let dur = (frag["duration"] as? NSNumber)?.doubleValue ?? (Double(rows * columns) / max(0.01, fps))
            guard dur > 0 else { continue }
            fragments.append(StoryboardFragment(url: url, startTime: cumulativeStart, duration: dur))
            cumulativeStart += dur
        }
        guard !fragments.isEmpty else { return nil }
        return StoryboardSpec(width: width, height: height, rows: rows, columns: columns, fps: max(0.01, fps), fragments: fragments)
    }

    static func mapStderrToError(_ stderr: String, exitCode: Int32) -> YouTubeDownloadError {
        let lower = stderr.lowercased()
        if lower.contains("private video") {
            return .videoUnavailable("This YouTube video is private and cannot be downloaded.")
        }
        if lower.contains("sign in to confirm your age") || lower.contains("age-restricted") {
            return .videoUnavailable("This YouTube video is age-restricted and requires sign-in.")
        }
        if lower.contains("not a bot") || lower.contains("sign in to confirm you") {
            return .videoUnavailable("YouTube requested sign-in verification. Select a browser or cookies.txt under Authentication below.")
        }
        if lower.contains("not made this video available in your country") || lower.contains("geo") {
            return .videoUnavailable("This YouTube video is geo-restricted in your region.")
        }
        if lower.contains("video unavailable") || lower.contains("members-only") {
            return .videoUnavailable("This YouTube video is unavailable or members-only.")
        }

        let errorLines = stderr
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("ERROR:") }
        if let lastError = errorLines.last {
            return .processFailed(lastError.replacingOccurrences(of: "ERROR:", with: "").trimmingCharacters(in: .whitespaces))
        }
        return .processFailed("yt-dlp exited with code \(exitCode).")
    }

    @concurrent
    func fetchMetadata(for url: URL, cookieSource: YouTubeCookieSource = .none) async throws -> YouTubeVideoMetadata {
        guard let ytDlp = locateYtDlp() else {
            throw YouTubeDownloadError.ytDlpNotInstalled
        }

        let (cookieArgs, ephemeralCookieFile) = try await resolveCookieArguments(for: cookieSource)
        defer {
            if let ephemeralCookieFile {
                try? FileManager.default.removeItem(at: ephemeralCookieFile)
            }
        }

        var args = [
            "--dump-single-json",
            "--no-playlist",
            "--no-warnings",
            "--skip-download",
            "--color", "never"
        ]
        args.append(contentsOf: cookieArgs)
        args.append(url.absoluteString)

        let result = try await runProcess(
            executableURL: ytDlp,
            arguments: args,
            timeoutSeconds: cookieSource == .none ? 20 : 60,
            onStdoutLine: nil
        )

        guard result.exitCode == 0 else {
            throw Self.mapStderrToError(result.stderr, exitCode: result.exitCode)
        }
        return try Self.parseMetadataJSON(result.stdoutData)
    }

    @concurrent
    func download(
        url: URL,
        maxHeight: Int,
        cookieSource: YouTubeCookieSource = .none,
        outputDirectory: URL,
        onProgress: (@Sendable (Double?) -> Void)?
    ) async throws -> URL {
        guard let ytDlp = locateYtDlp() else {
            throw YouTubeDownloadError.ytDlpNotInstalled
        }

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let template = outputDirectory.appending(path: "source.%(ext)s").path

        let (cookieArgs, ephemeralCookieFile) = try await resolveCookieArguments(for: cookieSource)
        defer {
            if let ephemeralCookieFile {
                try? FileManager.default.removeItem(at: ephemeralCookieFile)
            }
        }

        var args = [
            "--no-playlist",
            "--newline",
            "--color", "never",
            "--progress-template", "download:%(progress._percent_str)s",
            "-f", Self.formatSelector(maxHeight: maxHeight),
            "-o", template
        ]
        args.append(contentsOf: cookieArgs)
        if let ffmpeg = locateFFmpeg() {
            args.append(contentsOf: ["--ffmpeg-location", ffmpeg.deletingLastPathComponent().path])
        }
        args.append(url.absoluteString)

        let result = try await runProcess(
            executableURL: ytDlp,
            arguments: args,
            timeoutSeconds: nil,
            onStdoutLine: { line in
                if let p = Self.parseProgressLine(line) {
                    onProgress?(p)
                } else if line.trimmingCharacters(in: .whitespaces).hasPrefix("download:") {
                    onProgress?(nil)
                }
            }
        )

        guard result.exitCode == 0 else {
            throw Self.mapStderrToError(result.stderr, exitCode: result.exitCode)
        }

        let files = try FileManager.default.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: nil)
        guard let downloaded = files.first(where: {
            $0.lastPathComponent.hasPrefix("source.") &&
            !$0.pathExtension.lowercased().hasSuffix("part") &&
            $0.pathExtension.lowercased() != "ytdl"
        }) else {
            throw YouTubeDownloadError.outputFileNotFound
        }
        return downloaded
    }

    @concurrent
    func normalizeIfNeeded(
        inputURL: URL,
        trimRange: CMTimeRange?,
        outputDirectory: URL
    ) async throws -> NormalizedVideo {
        // Test if AVAssetReader can decode this file natively (e.g. H.264/HEVC MP4/MOV)
        if await canAVAssetReaderDecode(url: inputURL) {
            return NormalizedVideo(url: inputURL, wasPreTrimmed: false)
        }

        // 1440p/4K YouTube VP9 (.webm) or AV1 (.mp4) on M1 Pro requires ffmpeg hardware VideoToolbox normalization
        guard let ffmpeg = locateFFmpeg() else {
            throw YouTubeDownloadError.ffmpegNotInstalled
        }

        let normalizedURL = outputDirectory.appending(path: "normalized.mov")
        try? FileManager.default.removeItem(at: normalizedURL)

        var args = ["-y", "-hide_banner", "-loglevel", "error"]
        var preTrimmed = false
        if let trimRange {
            let start = max(0, CMTimeGetSeconds(trimRange.start))
            let dur = CMTimeGetSeconds(trimRange.duration)
            if start.isFinite && dur.isFinite && dur >= 0.5 {
                args.append(contentsOf: ["-ss", String(format: "%.3f", start)])
                args.append(contentsOf: ["-i", inputURL.path])
                args.append(contentsOf: ["-t", String(format: "%.3f", dur)])
                preTrimmed = true
            } else {
                args.append(contentsOf: ["-i", inputURL.path])
            }
        } else {
            args.append(contentsOf: ["-i", inputURL.path])
        }

        args.append(contentsOf: [
            "-an",
            "-c:v", "h264_videotoolbox",
            "-b:v", "40M",
            "-pix_fmt", "yuv420p",
            normalizedURL.path
        ])

        let result = try await runProcess(
            executableURL: ffmpeg,
            arguments: args,
            timeoutSeconds: nil,
            onStdoutLine: nil
        )

        guard result.exitCode == 0, FileManager.default.fileExists(atPath: normalizedURL.path) else {
            throw YouTubeDownloadError.processFailed(result.stderr.isEmpty ? "ffmpeg normalization failed (\(result.exitCode))." : result.stderr)
        }

        return NormalizedVideo(url: normalizedURL, wasPreTrimmed: preTrimmed)
    }

    private func resolveCookieArguments(for cookieSource: YouTubeCookieSource) async throws -> ([String], URL?) {
        if case .browser(let spec) = cookieSource, spec.hasPrefix("helium:") {
            let profilePath = String(spec.dropFirst("helium:".count))
            let tempFile = FileManager.default.temporaryDirectory
                .appending(path: "videopaper-helium-cookies-\(UUID().uuidString).txt")
            try await HeliumCookieExporter.exportYouTubeCookies(fromProfilePath: profilePath, to: tempFile)
            return (["--cookies", tempFile.path], tempFile)
        }
        return (cookieSource.ytDlpArguments, nil)
    }

    private func canAVAssetReaderDecode(url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first,
              let reader = try? AVAssetReader(asset: asset) else {
            return false
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        let sample = output.copyNextSampleBuffer()
        reader.cancelReading()
        return sample != nil
    }

    private struct ProcessResult: Sendable {
        let exitCode: Int32
        let stdoutData: Data
        let stderr: String
    }

    private final class ProcessState: @unchecked Sendable {
        struct Box {
            var process: Process?
            var isCancelled = false
            var stdoutBuffer = Data()
            var stderrBuffer = Data()
            var lineRemainder = Data()
        }
        let lock = OSAllocatedUnfairLock<Box>(initialState: Box())
    }

    private func runProcess(
        executableURL: URL,
        arguments: [String],
        timeoutSeconds: Double?,
        onStdoutLine: (@Sendable (String) -> Void)?
    ) async throws -> ProcessResult {
        let state = ProcessState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments
                process.environment = Self.augmentedEnvironment()

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let alreadyCancelled: Bool = state.lock.withLock { box in
                    if box.isCancelled { return true }
                    box.process = process
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                // Drain stdout and stderr concurrently to avoid 64 KB pipe deadlocks
                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        handle.readabilityHandler = nil
                        return
                    }
                    let linesToEmit: [String] = state.lock.withLock { box in
                        box.stdoutBuffer.append(chunk)
                        guard onStdoutLine != nil else { return [] }
                        box.lineRemainder.append(chunk)
                        var lines: [String] = []
                        while let nlIndex = box.lineRemainder.firstIndex(of: 0x0A) {
                            let lineData = box.lineRemainder[..<nlIndex]
                            box.lineRemainder.removeSubrange(...nlIndex)
                            if let line = String(data: lineData, encoding: .utf8) {
                                lines.append(line)
                            }
                        }
                        return lines
                    }
                    if let onStdoutLine {
                        for line in linesToEmit {
                            onStdoutLine(line)
                        }
                    }
                }

                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        handle.readabilityHandler = nil
                        return
                    }
                    state.lock.withLock { box in
                        box.stderrBuffer.append(chunk)
                    }
                }

                var timeoutWorkItem: DispatchWorkItem?
                if let timeoutSeconds {
                    let item = DispatchWorkItem {
                        state.lock.withLock { box in
                            box.isCancelled = true
                            if let p = box.process, p.isRunning {
                                p.terminate()
                            }
                        }
                    }
                    timeoutWorkItem = item
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
                }

                process.terminationHandler = { terminatedProcess in
                    timeoutWorkItem?.cancel()
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil

                    let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let remainingStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                    let (wasCancelled, stdoutData, stderrData): (Bool, Data, Data) = state.lock.withLock { box in
                        box.stdoutBuffer.append(remainingStdout)
                        box.stderrBuffer.append(remainingStderr)
                        box.process = nil
                        return (box.isCancelled, box.stdoutBuffer, box.stderrBuffer)
                    }

                    if wasCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    let stderrString = String(data: stderrData, encoding: .utf8) ?? ""
                    continuation.resume(returning: ProcessResult(
                        exitCode: terminatedProcess.terminationStatus,
                        stdoutData: stdoutData,
                        stderr: stderrString
                    ))
                }

                do {
                    try process.run()
                } catch {
                    timeoutWorkItem?.cancel()
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    state.lock.withLock { $0.process = nil }
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            state.lock.withLock { box in
                box.isCancelled = true
                if let p = box.process, p.isRunning {
                    p.terminate()
                }
            }
        }
    }
}

//
//  YouTubeDownloadServiceTests.swift
//  VideoPaperTests
//

import Foundation
import CoreMedia
import Testing
@testable import VideoPaper

struct YouTubeDownloadServiceTests {
    @Test func validatesYouTubeURLsAndRejectsOthers() throws {
        let valid = [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://youtube.com/shorts/abc123",
            "https://m.youtube.com/watch?v=xyz"
        ]
        for raw in valid {
            let url = try YouTubeDownloadService.validateYouTubeURL(raw)
            #expect(url.scheme == "https")
        }

        let invalid = [
            "",
            "not a url",
            "file:///etc/passwd",
            "https://vimeo.com/12345",
            "ftp://youtube.com/watch?v=123"
        ]
        for raw in invalid {
            #expect(throws: YouTubeDownloadError.invalidURL) {
                _ = try YouTubeDownloadService.validateYouTubeURL(raw)
            }
        }
    }

    @Test func parsesTimestampsAndBuildsTimeRanges() throws {
        #expect(try YouTubeDownloadService.parseTimestamp("15") == 15)
        #expect(try YouTubeDownloadService.parseTimestamp("1:30") == 90)
        #expect(try YouTubeDownloadService.parseTimestamp("0:05.5") == 5.5)
        #expect(try YouTubeDownloadService.parseTimestamp("1:02:03") == 3723)

        #expect(throws: YouTubeDownloadError.self) {
            _ = try YouTubeDownloadService.parseTimestamp("1:75")
        }

        let none = try YouTubeDownloadService.buildTimeRange(startText: "", endText: "", totalDuration: 60)
        #expect(none == nil)

        let range = try #require(try YouTubeDownloadService.buildTimeRange(startText: "0:10", endText: "0:25", totalDuration: 60))
        #expect(abs(CMTimeGetSeconds(range.start) - 10.0) < 0.01)
        #expect(abs(CMTimeGetSeconds(range.duration) - 15.0) < 0.01)

        #expect(throws: YouTubeDownloadError.invalidTrimRange) {
            _ = try YouTubeDownloadService.buildTimeRange(startText: "0:30", endText: "0:10", totalDuration: 60)
        }
    }

    @Test func parsesMetadataAndRejectsLivestreams() throws {
        let validJSON = """
        {
          "id": "abc123XYZ",
          "title": "Tokyo Night Walk 4K",
          "duration": 245.5,
          "thumbnail": "https://i.ytimg.com/vi/abc123XYZ/maxresdefault.jpg",
          "is_live": false,
          "formats": [
            {"height": 1080},
            {"height": 2160}
          ]
        }
        """.data(using: .utf8)!

        let meta = try YouTubeDownloadService.parseMetadataJSON(validJSON)
        #expect(meta.id == "abc123XYZ")
        #expect(meta.title == "Tokyo Night Walk 4K")
        #expect(meta.durationSeconds == 245.5)
        #expect(meta.maxAvailableHeight == 2160)

        let liveJSON = """
        {"id": "live1", "title": "24/7 Lofi", "is_live": true, "duration": 0}
        """.data(using: .utf8)!
        #expect(throws: YouTubeDownloadError.livestreamNotSupported) {
            _ = try YouTubeDownloadService.parseMetadataJSON(liveJSON)
        }
    }

    @Test func parsesProgressLinesAndFormatsSelectors() {
        #expect(YouTubeDownloadService.parseProgressLine("download: 42.5%") == 0.425)
        #expect(YouTubeDownloadService.parseProgressLine("download: 100.0%") == 1.0)
        #expect(YouTubeDownloadService.parseProgressLine("download: NA") == nil)
        #expect(YouTubeDownloadService.parseProgressLine("[info] unrelated") == nil)

        let sel1080 = YouTubeDownloadService.formatSelector(maxHeight: 1080)
        #expect(sel1080.contains("avc1"))
        #expect(sel1080.contains("height<=1080"))

        let sel4K = YouTubeDownloadService.formatSelector(maxHeight: 2160)
        #expect(sel4K.contains("vp9"))
        #expect(sel4K.contains("height<=2160"))
    }

    @Test func mapsCommonStderrErrors() {
        let priv = YouTubeDownloadService.mapStderrToError("ERROR: [youtube] xyz: Private video. Sign in if you've been granted access", exitCode: 1)
        #expect(priv == .videoUnavailable("This YouTube video is private and cannot be downloaded."))

        let age = YouTubeDownloadService.mapStderrToError("ERROR: Sign in to confirm your age", exitCode: 1)
        #expect(age == .videoUnavailable("This YouTube video is age-restricted and requires sign-in."))

        let geo = YouTubeDownloadService.mapStderrToError("ERROR: The uploader has not made this video available in your country", exitCode: 1)
        #expect(geo == .videoUnavailable("This YouTube video is geo-restricted in your region."))

        let bot = YouTubeDownloadService.mapStderrToError("ERROR: [youtube] PVGVoT339-c: Sign in to confirm you're not a bot.", exitCode: 1)
        #expect(bot == .videoUnavailable("YouTube requested sign-in verification. Select a browser or cookies.txt under Authentication below."))
    }

    @Test func cookieSourceGeneratesExpectedYtDlpArgumentsAndPersists() throws {
        #expect(YouTubeCookieSource.none.ytDlpArguments == [])
        #expect(YouTubeCookieSource.browser("safari").ytDlpArguments == ["--cookies-from-browser", "safari"])
        #expect(YouTubeCookieSource.cookiesFile("/tmp/cookies.txt").ytDlpArguments == ["--cookies", "/tmp/cookies.txt"])

        let suite = "com.deandre.VideoPaperCookieTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = YouTubeCookieSettingsStore(userDefaults: defaults)
        store.save(.cookiesFile("/Users/me/VideoPaper/cookies.txt"))
        #expect(store.load() == .cookiesFile("/Users/me/VideoPaper/cookies.txt"))
    }

    @Test func discoversHeliumProfilesFromLocalState() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appending(path: "VPHeliumTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let p3 = tempRoot.appending(path: "Profile 3", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: p3, withIntermediateDirectories: true)
        try Data().write(to: p3.appending(path: "Cookies"))

        let localState = """
        {
          "profile": {
            "info_cache": {
              "Profile 3": { "name": "Personal" },
              "Profile 4": { "name": "Work" }
            }
          }
        }
        """
        try localState.data(using: .utf8)!.write(to: tempRoot.appending(path: "Local State"))

        let browsers = YouTubeCookieSource.discoverInstalledBrowsers(
            homeDirectoryURL: tempRoot,
            heliumRootURL: tempRoot,
            checkApplicationsFolder: false
        )
        let heliumPersonal = try #require(browsers.first { $0.label == "Helium (Personal)" })
        #expect(heliumPersonal.id == "helium:\(p3.path)")
        // Profile 4 has no Cookies file and no other browsers exist in tempRoot
        #expect(browsers.count == 1)
    }

    @Test func subprocessStreamingAndCancellationOffline() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VPYtSubprocTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Fake yt-dlp shell script that emits progress lines and creates source.mp4
        let scriptURL = tempDir.appending(path: "fake-yt-dlp.sh")
        let script = """
        #!/bin/sh
        echo "download: 25.0%"
        echo "download: 75.0%"
        echo "download: 100.0%"
        touch "\(tempDir.path)/out/source.mp4"
        exit 0
        """
        try script.data(using: .utf8)!.write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let service = YouTubeDownloadService(ytDlpOverrideURL: scriptURL)
        let outDir = tempDir.appending(path: "out", directoryHint: .isDirectory)
        let url = try YouTubeDownloadService.validateYouTubeURL("https://youtu.be/test123")

        let downloaded = try await service.download(
            url: url,
            maxHeight: 1080,
            outputDirectory: outDir,
            onProgress: nil
        )
        #expect(downloaded.lastPathComponent == "source.mp4")

        // Cancellation test: sleeping script should terminate cleanly on Task.cancel()
        let sleepScript = tempDir.appending(path: "sleep-yt-dlp.sh")
        try "#!/bin/sh\nsleep 10\n".data(using: .utf8)!.write(to: sleepScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sleepScript.path)

        let slowService = YouTubeDownloadService(ytDlpOverrideURL: sleepScript)
        let cancelTask = Task {
            try await slowService.download(
                url: url,
                maxHeight: 1080,
                outputDirectory: tempDir.appending(path: "cancel-out", directoryHint: .isDirectory),
                onProgress: nil
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        cancelTask.cancel()

        do {
            _ = try await cancelTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }
}

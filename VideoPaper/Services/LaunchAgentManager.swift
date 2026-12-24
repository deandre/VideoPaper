//
//  LaunchAgentManager.swift
//  VideoPaper
//

import Foundation

enum LaunchAgentError: LocalizedError, Sendable {
    case appNotInApplications(URL)

    var errorDescription: String? {
        switch self {
        case .appNotInApplications(let url):
            return "Move VideoPaper.app to /Applications before enabling Launch at Login (currently running from \(url.path))."
        }
    }
}

struct LaunchAgentManager: Sendable {
    static let label = "com.deandre.VideoPaper.login"

    let launchAgentsDirectoryURL: URL
    let executablePathProvider: @Sendable () -> URL

    init(
        launchAgentsDirectoryURL: URL? = nil,
        executablePathProvider: (@Sendable () -> URL)? = nil
    ) {
        self.launchAgentsDirectoryURL = launchAgentsDirectoryURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/LaunchAgents", directoryHint: .isDirectory)
        self.executablePathProvider = executablePathProvider ?? {
            Bundle.main.executableURL ?? URL(fileURLWithPath: "/Applications/VideoPaper.app/Contents/MacOS/VideoPaper")
        }
    }

    var plistURL: URL {
        launchAgentsDirectoryURL.appending(path: "\(Self.label).plist")
    }

    var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    func setEnabled(_ enabled: Bool) throws {
        let fm = FileManager.default
        if enabled {
            let executableURL = executablePathProvider()
            try fm.createDirectory(at: launchAgentsDirectoryURL, withIntermediateDirectories: true)

            let plist: [String: Any] = [
                "Label": Self.label,
                "ProgramArguments": [executableURL.path, "--background"],
                "RunAtLoad": true,
                "ProcessType": "Interactive"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        } else {
            if fm.fileExists(atPath: plistURL.path) {
                try fm.removeItem(at: plistURL)
            }
        }
    }

    /// Ensures an already-enabled LaunchAgent plist includes `--background` and the current executable path.
    func refreshIfEnabled() throws {
        guard isEnabled else { return }
        let expectedArgs = [executablePathProvider().path, "--background"]
        if let data = try? Data(contentsOf: plistURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let currentArgs = dict["ProgramArguments"] as? [String],
           currentArgs == expectedArgs {
            return
        }
        try setEnabled(true)
    }
}

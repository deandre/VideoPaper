//
//  VideoPaperApp.swift
//  VideoPaper
//

import SwiftUI
import AppKit

@MainActor
final class VideoPaperAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedCoordinator: WallpaperCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let coordinator = Self.sharedCoordinator else { return }
        Task { @MainActor in
            await coordinator.loadIfNeeded()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.sharedCoordinator?.cancelActiveImport()
        Self.sharedCoordinator?.shutdownDesktopPlayback()
    }
}

@main
struct VideoPaperApp: App {
    @NSApplicationDelegateAdaptor(VideoPaperAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    private let isRunningTests: Bool
    @State private var coordinator: WallpaperCoordinator?

    init() {
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningTests = runningTests
        if runningTests {
            self._coordinator = State(initialValue: nil)
        } else {
            let coord = WallpaperCoordinator()
            VideoPaperAppDelegate.sharedCoordinator = coord
            self._coordinator = State(initialValue: coord)
        }
    }

    var body: some Scene {
        Window("VideoPaper", id: "main") {
            if isRunningTests {
                Color.clear
                    .frame(width: 1, height: 1)
            } else if let coordinator {
                ContentView(coordinator: coordinator)
            }
        }
        .defaultSize(width: 860, height: 560)

        MenuBarExtra(
            "VideoPaper",
            systemImage: coordinator?.isDesktopActivelyPlaying == true ? "play.rectangle.fill" : "film.stack",
            isInserted: .constant(!isRunningTests)
        ) {
            if let coordinator {
                menuBarContent(coordinator: coordinator)
            }
        }
    }

    @ViewBuilder
    private func menuBarContent(coordinator: WallpaperCoordinator) -> some View {
        Text(coordinator.desktopStatusSummary)

        Divider()

        if coordinator.activeDesktopWallpaper != nil {
            Button(coordinator.isUserPaused ? "Resume Desktop Playback" : "Pause Desktop Playback") {
                coordinator.toggleUserPaused()
            }
            Button("Stop Live Desktop") {
                coordinator.stopDesktopPlayback()
            }
        }

        if coordinator.isLoaded {
            if coordinator.sortedWallpapers.isEmpty {
                Button("Open VideoPaper to Import…") {
                    openMainWindow()
                }
            } else {
                Menu("Play on Desktop") {
                    ForEach(coordinator.sortedWallpapers) { wallpaper in
                        Button {
                            coordinator.startDesktopPlayback(for: wallpaper.id)
                        } label: {
                            if coordinator.activeDesktopWallpaper?.id == wallpaper.id {
                                Label(wallpaper.name, systemImage: "checkmark")
                            } else {
                                Text(wallpaper.name)
                            }
                        }
                    }
                }
            }
        }

        Divider()

        Toggle(
            "Pause in Low Power Mode",
            isOn: Binding(
                get: { coordinator.desktopPlaybackSettings.pauseInLowPowerMode },
                set: { coordinator.setPauseInLowPowerMode($0) }
            )
        )

        Toggle(
            "Pause on Battery",
            isOn: Binding(
                get: { coordinator.desktopPlaybackSettings.pauseOnBattery },
                set: { coordinator.setPauseOnBattery($0) }
            )
        )

        Toggle(
            "Launch at Login",
            isOn: Binding(
                get: { coordinator.launchAtLoginEnabled },
                set: { coordinator.setLaunchAtLogin($0) }
            )
        )

        Divider()

        Button("Open VideoPaper") {
            openMainWindow()
        }

        Button("Open ~/VideoPaper Folder") {
            let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "VideoPaper", directoryHint: .isDirectory)
            NSWorkspace.shared.open(folder)
        }

        Button("Open Wallpaper Settings…") {
            coordinator.openWallpaperSettings()
        }

        Divider()

        Button("Quit VideoPaper") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

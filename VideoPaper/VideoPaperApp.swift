//
//  VideoPaperApp.swift
//  VideoPaper
//

import SwiftUI
import AppKit

@MainActor
final class VideoPaperAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedCoordinator: WallpaperCoordinator?
    static var openMainWindowAction: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("VideoPaper stays resident in the menu bar")
        guard let coordinator = Self.sharedCoordinator else { return }
        Task { @MainActor in
            await coordinator.loadIfNeeded()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let hasMainWindow = sender.windows.contains { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }
        if !hasMainWindow {
            Self.openMainWindowAction?()
        }
        return true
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
        WindowGroup("VideoPaper", id: "main") {
            if isRunningTests {
                Color.clear
                    .frame(width: 1, height: 1)
            } else if let coordinator {
                ContentView(coordinator: coordinator)
                    .onAppear {
                        VideoPaperAppDelegate.openMainWindowAction = { [openWindow] in
                            Self.bringMainWindowToFront(openWindow: openWindow)
                        }
                    }
            }
        }
        .defaultSize(width: 860, height: 560)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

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
        Self.bringMainWindowToFront(openWindow: openWindow)
    }

    @MainActor
    private static func bringMainWindowToFront(openWindow: OpenWindowAction) {
        if let existing = NSApp.windows.first(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

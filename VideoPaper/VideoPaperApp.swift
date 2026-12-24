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
    private static var allowExplicitQuit = false

    private var windowCloseObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("VideoPaper stays resident in the menu bar")
        installWindowCloseObserver()

        guard let coordinator = Self.sharedCoordinator else { return }
        coordinator.refreshLaunchAgentIfNeeded()
        Task { @MainActor in
            await coordinator.loadIfNeeded()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let explicit = Self.allowExplicitQuit
        Self.allowExplicitQuit = false

        let hasActiveWallpaper = Self.sharedCoordinator?.activeDesktopWallpaper != nil
        let isSystemQuit = Self.isCurrentEventSystemPowerOrLogout()

        if Self.shouldInterceptTermination(
            explicitQuit: explicit,
            hasActiveDesktopWallpaper: hasActiveWallpaper,
            isSystemPowerOrLogoutEvent: isSystemQuit
        ) {
            Self.dismissMainWindowsToMenuBar()
            return .terminateCancel
        }
        return .terminateNow
    }

    static func shouldInterceptTermination(
        explicitQuit: Bool,
        hasActiveDesktopWallpaper: Bool,
        isSystemPowerOrLogoutEvent: Bool
    ) -> Bool {
        if explicitQuit || isSystemPowerOrLogoutEvent {
            return false
        }
        return hasActiveDesktopWallpaper
    }

    static func quitExplicitly() {
        allowExplicitQuit = true
        NSApp.terminate(nil)
    }

    static func dismissMainWindowsToMenuBar() {
        let mainWindows = NSApp.windows.filter { isMainAppWindow($0) && ($0.isVisible || $0.isMiniaturized) }
        if mainWindows.isEmpty {
            scheduleAccessoryPolicyIfNoMainWindows()
        } else {
            for window in mainWindows {
                window.close()
            }
        }
    }

    private static func isCurrentEventSystemPowerOrLogout() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }
        let reasonDesc = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
            ?? event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        guard let reasonDesc else {
            return false
        }
        let rawCode = reasonDesc.enumCodeValue != 0 ? reasonDesc.enumCodeValue : reasonDesc.typeCodeValue
        let systemReasons: Set<OSType> = [
            OSType(kAEShutDown),
            OSType(kAERestart),
            OSType(kAEQuitAll),
            OSType(kAELogOut),
            OSType(kAEReallyLogOut),
            OSType(kAEShowRestartDialog),
            OSType(kAEShowShutdownDialog)
        ]
        return systemReasons.contains(rawCode)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let hasMainWindow = sender.windows.contains { Self.isMainAppWindow($0) && ($0.isVisible || $0.isMiniaturized) }
        if !hasMainWindow {
            Self.openMainWindowAction?()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
        Self.sharedCoordinator?.cancelActiveImport()
        Self.sharedCoordinator?.shutdownDesktopPlayback()
    }

    static func isMainAppWindow(_ window: NSWindow) -> Bool {
        window.canBecomeMain && window.sheetParent == nil && window.level == .normal
    }

    private func installWindowCloseObserver() {
        guard windowCloseObserver == nil else { return }
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let closingWindow = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard Self.isMainAppWindow(closingWindow) else { return }
                let closingID = ObjectIdentifier(closingWindow)
                Self.scheduleAccessoryPolicyIfNoMainWindows(excluding: closingID)
            }
        }
    }

    static func scheduleAccessoryPolicyIfNoMainWindows(excluding closingID: ObjectIdentifier? = nil) {
        // Wait one runloop turn so AppKit finishes ordering out the closing window.
        DispatchQueue.main.async {
            let hasOtherMainWindow = NSApp.windows.contains { window in
                if let closingID, ObjectIdentifier(window) == closingID {
                    return false
                }
                return isMainAppWindow(window) && (window.isVisible || window.isMiniaturized)
            }
            guard !hasOtherMainWindow else { return }
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async {
                sharedCoordinator?.ensureDesktopWindowsVisible()
            }
        }
    }
}

@main
struct VideoPaperApp: App {
    @NSApplicationDelegateAdaptor(VideoPaperAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    private let isRunningTests: Bool
    private let isBackgroundLaunch: Bool
    @State private var coordinator: WallpaperCoordinator?

    init() {
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningTests = runningTests
        self.isBackgroundLaunch = CommandLine.arguments.contains("--background")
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
                        registerOpenMainWindowAction()
                        if NSApp.activationPolicy() != .regular {
                            NSApp.setActivationPolicy(.regular)
                            DispatchQueue.main.async {
                                NSApp.activate()
                            }
                        }
                    }
                    .onDisappear {
                        VideoPaperAppDelegate.scheduleAccessoryPolicyIfNoMainWindows()
                    }
            }
        }
        .defaultSize(width: 860, height: 560)
        .defaultLaunchBehavior(isBackgroundLaunch ? .suppressed : .automatic)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appTermination) {
                if coordinator?.activeDesktopWallpaper != nil {
                    Button("Close to Menu Bar") {
                        VideoPaperAppDelegate.dismissMainWindowsToMenuBar()
                    }
                    .keyboardShortcut("q")
                } else {
                    Button("Quit VideoPaper") {
                        VideoPaperAppDelegate.quitExplicitly()
                    }
                    .keyboardShortcut("q")
                }
            }
        }

        MenuBarExtra(isInserted: .constant(!isRunningTests)) {
            if let coordinator {
                menuBarContent(coordinator: coordinator)
            }
        } label: {
            Image(systemName: coordinator?.isDesktopActivelyPlaying == true ? "play.rectangle.fill" : "film.stack")
                .accessibilityLabel("VideoPaper")
                .onAppear {
                    registerOpenMainWindowAction()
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
            VideoPaperAppDelegate.quitExplicitly()
        }
    }

    private func registerOpenMainWindowAction() {
        VideoPaperAppDelegate.openMainWindowAction = { [openWindow] in
            Self.bringMainWindowToFront(openWindow: openWindow)
        }
    }

    private func openMainWindow() {
        Self.bringMainWindowToFront(openWindow: openWindow)
    }

    @MainActor
    private static func bringMainWindowToFront(openWindow: OpenWindowAction) {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if let existing = NSApp.windows.first(where: { VideoPaperAppDelegate.isMainAppWindow($0) && ($0.isVisible || $0.isMiniaturized) }) {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
        NSApp.activate()
        // Follow up on the next runloop turn after WindowServer finishes promoting to .regular
        // and MenuBarExtra finishes closing its tracking session.
        DispatchQueue.main.async {
            NSApp.activate()
            if let mainWindow = NSApp.windows.first(where: { VideoPaperAppDelegate.isMainAppWindow($0) && $0.isVisible }) {
                mainWindow.makeKeyAndOrderFront(nil)
            }
        }
    }
}

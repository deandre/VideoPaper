//
//  DesktopPlaybackController.swift
//  VideoPaper
//

import Foundation
import AppKit
import AVFoundation
import CoreGraphics

@MainActor
protocol DesktopPlaybackControlling: AnyObject {
    func start(videoURL: URL, revision: Int)
    func setPlaying(_ shouldPlay: Bool)
    func ensureWindowsVisible()
    func stop()
}

/// Borderless, click-through NSWindow pinned directly above Apple's static wallpaper
/// and strictly below Finder desktop icons, Desktop Widgets, Dock, and app windows.
private final class DesktopWallpaperWindow: NSWindow {
    private let playerContainerView: DesktopPlayerView

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Prevent AppKit from clamping the window below the menu bar / notch.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(screen: NSScreen, player: AVQueuePlayer) {
        self.playerContainerView = DesktopPlayerView(frame: NSRect(origin: .zero, size: screen.frame.size), player: player)
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        self.ignoresMouseEvents = true
        self.isOpaque = true
        self.backgroundColor = .black
        self.hasShadow = false
        self.canHide = false
        self.isReleasedWhenClosed = false
        self.animationBehavior = .none
        self.contentView = playerContainerView
        self.setFrame(screen.frame, display: true)
    }

    func updateScreenFrame(_ frame: NSRect) {
        if self.frame != frame {
            self.setFrame(frame, display: true)
        }
    }

    func updatePlayer(_ player: AVQueuePlayer?) {
        playerContainerView.setPlayer(player)
    }
}

private final class DesktopPlayerView: NSView {
    private let playerLayer = AVPlayerLayer()

    init(frame frameRect: NSRect, player: AVQueuePlayer) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.player = player
        playerLayer.frame = bounds
        playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        if let rootLayer = layer, playerLayer.superlayer !== rootLayer {
            rootLayer.addSublayer(playerLayer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        if let scale = window?.backingScaleFactor {
            playerLayer.contentsScale = scale
        }
        CATransaction.commit()
    }

    func setPlayer(_ player: AVQueuePlayer?) {
        playerLayer.player = player
    }
}

@MainActor
final class DesktopPlaybackController: DesktopPlaybackControlling {
    private var windowsByDisplayID: [CGDirectDisplayID: DesktopWallpaperWindow] = [:]
    private var queuePlayer: AVQueuePlayer?
    private var playerLooper: AVPlayerLooper?
    private var currentVideoURL: URL?
    private var currentRevision: Int?
    private var shouldBePlaying = false

    private var screenObserver: NSObjectProtocol?
    private var looperStatusObservation: NSKeyValueObservation?
    private var failedToPlayObserver: NSObjectProtocol?
    private var playbackActivity: NSObjectProtocol?

    func start(videoURL: URL, revision: Int) {
        let needsRebuild = currentVideoURL != videoURL || currentRevision != revision || queuePlayer == nil
        currentVideoURL = videoURL
        currentRevision = revision

        if needsRebuild {
            rebuildPlayer(for: videoURL)
        }

        reconcileScreenWindows()
        installScreenObserverIfNeeded()

        if shouldBePlaying {
            queuePlayer?.play()
        }
    }

    func setPlaying(_ shouldPlay: Bool) {
        shouldBePlaying = shouldPlay
        guard let queuePlayer else {
            endPlaybackActivity()
            return
        }

        if shouldPlay {
            beginPlaybackActivity()
            // If looper failed (e.g. after hardware decode reset on wake), rebuild cleanly
            if playerLooper?.status == .failed, let url = currentVideoURL {
                rebuildPlayer(for: url)
            }
            self.queuePlayer?.play()
        } else {
            queuePlayer.pause()
            endPlaybackActivity()
        }
    }

    func ensureWindowsVisible() {
        guard !windowsByDisplayID.isEmpty else { return }
        for window in windowsByDisplayID.values {
            window.orderFrontRegardless()
        }
    }

    func stop() {
        shouldBePlaying = false
        currentVideoURL = nil
        currentRevision = nil

        endPlaybackActivity()
        removeScreenObserver()
        tearDownPlayer()

        for window in windowsByDisplayID.values {
            window.updatePlayer(nil)
            window.orderOut(nil)
            window.close()
        }
        windowsByDisplayID.removeAll()
    }

    private func rebuildPlayer(for url: URL) {
        tearDownPlayer()

        let asset = AVURLAsset(url: url)
        let templateItem = AVPlayerItem(asset: asset)
        let player = AVQueuePlayer()
        player.isMuted = true
        player.volume = 0
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.automaticallyWaitsToMinimizeStalling = false

        let looper = AVPlayerLooper(player: player, templateItem: templateItem)

        self.queuePlayer = player
        self.playerLooper = looper

        for window in windowsByDisplayID.values {
            window.updatePlayer(player)
        }

        looperStatusObservation = looper.observe(\.status, options: [.new]) { [weak self] looper, _ in
            guard looper.status == .failed else { return }
            Task { @MainActor [weak self] in
                guard let self, let activeURL = self.currentVideoURL else { return }
                self.rebuildPlayer(for: activeURL)
                if self.shouldBePlaying {
                    self.queuePlayer?.play()
                }
            }
        }

        failedToPlayObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let failedItem = notification.object as? AVPlayerItem
            Task { @MainActor [weak self] in
                guard let self, let activeURL = self.currentVideoURL, self.shouldBePlaying else { return }
                if let failedItem {
                    let ownsItem = (self.playerLooper?.loopingPlayerItems.contains(failedItem) == true)
                        || (self.queuePlayer?.items().contains(failedItem) == true)
                    guard ownsItem else { return }
                }
                self.rebuildPlayer(for: activeURL)
                self.queuePlayer?.play()
            }
        }
    }

    private func tearDownPlayer() {
        looperStatusObservation?.invalidate()
        looperStatusObservation = nil

        if let failedToPlayObserver {
            NotificationCenter.default.removeObserver(failedToPlayObserver)
            self.failedToPlayObserver = nil
        }

        playerLooper?.disableLooping()
        playerLooper = nil
        queuePlayer?.pause()
        queuePlayer?.removeAllItems()
        queuePlayer = nil
    }

    private func reconcileScreenWindows() {
        guard let queuePlayer else { return }

        var activeDisplayIDs = Set<CGDirectDisplayID>()
        for screen in NSScreen.screens {
            guard let displayID = Self.displayID(for: screen) else { continue }
            activeDisplayIDs.insert(displayID)

            if let existing = windowsByDisplayID[displayID] {
                existing.updateScreenFrame(screen.frame)
                existing.updatePlayer(queuePlayer)
                existing.orderFrontRegardless()
            } else {
                let window = DesktopWallpaperWindow(screen: screen, player: queuePlayer)
                window.orderFrontRegardless()
                windowsByDisplayID[displayID] = window
            }
        }

        let removedIDs = Set(windowsByDisplayID.keys).subtracting(activeDisplayIDs)
        for id in removedIDs {
            if let window = windowsByDisplayID.removeValue(forKey: id) {
                window.updatePlayer(nil)
                window.orderOut(nil)
                window.close()
            }
        }
    }

    private func installScreenObserverIfNeeded() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileScreenWindows()
            }
        }
    }

    private func removeScreenObserver() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
    }

    private func beginPlaybackActivity() {
        guard playbackActivity == nil else { return }
        playbackActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Continuous desktop video wallpaper playback"
        )
    }

    private func endPlaybackActivity() {
        if let playbackActivity {
            ProcessInfo.processInfo.endActivity(playbackActivity)
            self.playbackActivity = nil
        }
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

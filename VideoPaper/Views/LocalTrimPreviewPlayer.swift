//
//  LocalTrimPreviewPlayer.swift
//  VideoPaper
//

import SwiftUI
import AppKit
import AVFoundation
import CoreMedia

/// Muted AVPlayerLayer preview that loops strictly inside `[startSeconds, endSeconds]`
/// and uses coalesced single-in-flight seeking when scrubbing trim handles.
struct LocalTrimPreviewPlayer: NSViewRepresentable {
    let url: URL
    let startSeconds: Double
    let endSeconds: Double
    let scrubTime: Double?
    var onPlayheadUpdate: ((Double) -> Void)?

    func makeNSView(context: Context) -> TrimPlayerContainerView {
        let view = TrimPlayerContainerView()
        context.coordinator.configure(url: url, on: view, start: startSeconds, end: endSeconds, onPlayheadUpdate: onPlayheadUpdate)
        return view
    }

    func updateNSView(_ nsView: TrimPlayerContainerView, context: Context) {
        context.coordinator.update(
            url: url,
            on: nsView,
            start: startSeconds,
            end: endSeconds,
            scrubTime: scrubTime,
            onPlayheadUpdate: onPlayheadUpdate
        )
    }

    static func dismantleNSView(_ nsView: TrimPlayerContainerView, coordinator: Coordinator) {
        coordinator.tearDown(on: nsView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator {
        private var player: AVPlayer?
        private var currentURL: URL?
        private var startSeconds: Double = 0
        private var endSeconds: Double = 0
        private var wasScrubbing = false
        private var isSeekInFlight = false
        private var pendingSeekTime: Double?

        private var endObserver: NSObjectProtocol?
        private var periodicObserver: Any?
        private var onPlayheadUpdate: ((Double) -> Void)?

        func configure(
            url: URL,
            on view: TrimPlayerContainerView,
            start: Double,
            end: Double,
            onPlayheadUpdate: ((Double) -> Void)?
        ) {
            tearDown(on: view)
            self.currentURL = url
            self.startSeconds = start
            self.endSeconds = end
            self.onPlayheadUpdate = onPlayheadUpdate

            let item = AVPlayerItem(url: url)
            if end > start {
                item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
            }

            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.volume = 0
            player.automaticallyWaitsToMinimizeStalling = false
            self.player = player
            view.setPlayer(player)

            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let player = self.player, !self.wasScrubbing else { return }
                    let target = CMTime(seconds: self.startSeconds, preferredTimescale: 600)
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                        Task { @MainActor [weak self] in
                            guard let self, !self.wasScrubbing else { return }
                            self.player?.play()
                        }
                    }
                }
            }

            let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
            periodicObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                let sec = CMTimeGetSeconds(time)
                guard sec.isFinite else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.wasScrubbing else { return }
                    self.onPlayheadUpdate?(sec)
                }
            }

            if start > 0 {
                player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            player.play()
        }

        func update(
            url: URL,
            on view: TrimPlayerContainerView,
            start: Double,
            end: Double,
            scrubTime: Double?,
            onPlayheadUpdate: ((Double) -> Void)?
        ) {
            self.onPlayheadUpdate = onPlayheadUpdate

            if currentURL != url || player == nil {
                configure(url: url, on: view, start: start, end: end, onPlayheadUpdate: onPlayheadUpdate)
                return
            }

            let boundsChanged = abs(start - startSeconds) > 0.01 || abs(end - endSeconds) > 0.01
            startSeconds = start
            endSeconds = end

            if boundsChanged, let item = player?.currentItem, end > start {
                item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
            }

            if let scrubTime {
                if !wasScrubbing {
                    wasScrubbing = true
                    player?.pause()
                }
                scheduleThrottledSeek(to: scrubTime, exact: false)
            } else if wasScrubbing {
                wasScrubbing = false
                let resumeAt = startSeconds
                scheduleThrottledSeek(to: resumeAt, exact: true) { [weak self] in
                    self?.player?.play()
                }
            } else if boundsChanged, let player {
                let current = CMTimeGetSeconds(player.currentTime())
                if !current.isFinite || current < start || current > end {
                    let target = CMTime(seconds: start, preferredTimescale: 600)
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                        Task { @MainActor [weak self] in
                            self?.player?.play()
                        }
                    }
                }
            }
        }

        private func scheduleThrottledSeek(to seconds: Double, exact: Bool, onComplete: (@MainActor () -> Void)? = nil) {
            if isSeekInFlight && !exact {
                pendingSeekTime = seconds
                return
            }
            guard let player else { return }

            isSeekInFlight = true
            pendingSeekTime = nil
            let cm = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
            let tol = exact ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)

            player.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSeekInFlight = false
                    if let next = self.pendingSeekTime {
                        self.pendingSeekTime = nil
                        self.scheduleThrottledSeek(to: next, exact: false)
                    } else {
                        onComplete?()
                    }
                }
            }
        }

        func tearDown(on view: TrimPlayerContainerView) {
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
                self.endObserver = nil
            }
            if let periodicObserver, let player {
                player.removeTimeObserver(periodicObserver)
                self.periodicObserver = nil
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            currentURL = nil
            view.setPlayer(nil)
        }
    }
}

final class TrimPlayerContainerView: NSView {
    private let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.frame = bounds
        playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        if let root = layer, playerLayer.superlayer !== root {
            root.addSublayer(playerLayer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func setPlayer(_ player: AVPlayer?) {
        playerLayer.player = player
    }
}

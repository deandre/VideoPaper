//
//  WallpaperDetailView.swift
//  VideoPaper
//

import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct WallpaperDetailView: View {
    let wallpaper: CustomWallpaper
    let onRequestReplaceVideo: (URL) -> Void
    let onDelete: () -> Void

    @Environment(WallpaperCoordinator.self) private var coordinator

    @State private var draft: CustomWallpaper
    @State private var isShowingThumbnailImporter = false
    @State private var isShowingVideoImporter = false
    @State private var isShowingSavedMessage = false
    @State private var cropStatusMessage: String?
    @State private var isHoveringVideo = false

    init(
        wallpaper: CustomWallpaper,
        onRequestReplaceVideo: @escaping (URL) -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.wallpaper = wallpaper
        self.onRequestReplaceVideo = onRequestReplaceVideo
        self.onDelete = onDelete
        self._draft = State(initialValue: wallpaper)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                videoPreviewSection

                desktopPlaybackControls

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Name", text: $draft.name)
                            .textFieldStyle(.plain)

                        Divider()

                        Toggle("Pinned (Top Level)", isOn: $draft.showInTopLevel)
                        Toggle("Include in Shuffle", isOn: $draft.includeInShuffle)

                        Divider()

                        HStack {
                            if let image = coordinator.thumbnailCache[wallpaper.id] {
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            } else {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(.quaternary)
                                    .frame(width: 48, height: 48)
                                    .overlay {
                                        Image(systemName: "photo")
                                            .foregroundStyle(.secondary)
                                    }
                            }

                            Spacer()

                            Button("Change Thumbnail") {
                                isShowingThumbnailImporter = true
                            }
                            .fileImporter(
                                isPresented: $isShowingThumbnailImporter,
                                allowedContentTypes: [.image, .png, .jpeg, .heic]
                            ) { result in
                                switch result {
                                case .success(let url):
                                    Task { await coordinator.updateThumbnail(for: wallpaper.id, from: url) }
                                case .failure(let error):
                                    coordinator.errorAlertItem = error
                                }
                            }
                        }
                        .onAssetDrop(
                            acceptedTypes: [.image],
                            allowedExtensions: ["png", "jpg", "jpeg", "heic"],
                            perform: { url in
                                Task { await coordinator.updateThumbnail(for: wallpaper.id, from: url) }
                            },
                            onError: { error in
                                coordinator.errorAlertItem = error
                            }
                        )

                        Divider()

                        HStack(spacing: 6) {
                            Image(systemName: wallpaper.isTemporalHEVC ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(wallpaper.isTemporalHEVC ? .green : .orange)
                            Text(statusSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox {
                    if isShowingSavedMessage {
                        Label("Saved", systemImage: "checkmark")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .foregroundStyle(.white)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8))
                    } else {
                        VStack(spacing: 8) {
                            HStack {
                                Button(role: .destructive) {
                                    draft = wallpaper
                                } label: {
                                    Label("Discard", systemImage: "eraser")
                                        .frame(maxWidth: .infinity)
                                }
                                .disabled(draft == wallpaper)

                                Button {
                                    Task {
                                        await coordinator.updateMetadata(draft)
                                        isShowingSavedMessage = true
                                    }
                                } label: {
                                    Label("Save", systemImage: "checkmark")
                                        .frame(maxWidth: .infinity)
                                }
                                .disabled(draft == wallpaper || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .tint(.accentColor)
                            }

                            Divider()

                            Button {
                                cropStatusMessage = nil
                                coordinator.cropBlackBars(for: wallpaper.id) { cropped in
                                    cropStatusMessage = cropped ? "Cropped black bars" : "No black bars detected"
                                }
                            } label: {
                                Label("Crop Black Bars", systemImage: "crop")
                                    .frame(maxWidth: .infinity)
                            }
                            .disabled(coordinator.activeImportJob != nil)

                            if let cropStatusMessage {
                                Text(cropStatusMessage)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Divider()

                            Button(role: .destructive) {
                                onDelete()
                            } label: {
                                Label("Delete Wallpaper", systemImage: "trash")
                                    .frame(maxWidth: .infinity)
                            }
                            .tint(.red)
                            .disabled(coordinator.activeImportJob != nil)
                        }
                    }
                }

                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .onChange(of: wallpaper) { _, newValue in
            draft = newValue
            cropStatusMessage = nil
        }
        .onChange(of: isShowingSavedMessage) { _, isShowing in
            guard isShowing else { return }
            Task {
                try? await Task.sleep(for: .seconds(2))
                isShowingSavedMessage = false
            }
        }
        .animation(.default, value: isShowingSavedMessage)
    }

    private var isPlayingOnDesktop: Bool {
        coordinator.activeDesktopWallpaper?.id == wallpaper.id
    }

    private var desktopPlaybackControls: some View {
        GroupBox {
            VStack(spacing: 8) {
                if isPlayingOnDesktop {
                    HStack(spacing: 8) {
                        Button {
                            coordinator.toggleUserPaused()
                        } label: {
                            Label(
                                coordinator.isUserPaused ? "Resume" : "Pause",
                                systemImage: coordinator.isUserPaused ? "play.fill" : "pause.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }

                        Button(role: .destructive) {
                            coordinator.stopDesktopPlayback()
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                    }

                    Text(coordinator.desktopStatusSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    if let active = coordinator.activeDesktopWallpaper {
                        Label("Live on desktop: \(active.name)", systemImage: "play.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Button {
                        coordinator.startDesktopPlayback(for: wallpaper.id)
                    } label: {
                        Label("Play on Desktop", systemImage: "play.rectangle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(coordinator.activeImportJob != nil)
                }
            }
        }
    }

    private var statusSummary: String {
        let total = max(0, Int(wallpaper.durationSeconds.rounded()))
        let duration = String(format: "%d:%02d", total / 60, total % 60)
        return wallpaper.isTemporalHEVC
            ? "10-bit Temporal HEVC · \(duration)"
            : "Standard Video · \(duration)"
    }

    private var videoPreviewSection: some View {
        let videoURL = coordinator.videoURL(for: wallpaper)
        return Button {
            isShowingVideoImporter = true
        } label: {
            LoopingVideoPlayerView(url: videoURL, revision: wallpaper.mediaRevision)
                .aspectRatio(1, contentMode: .fit)
                .disabled(true)
                .overlay {
                    Color.black.opacity(0.01)
                }
                .overlay(alignment: .bottom) {
                    if isHoveringVideo {
                        Text("Replace Video")
                            .font(.callout.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(.white)
                            .frame(height: 44)
                            .background(LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .bottom, endPoint: .top))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .onHover { isHoveringVideo = $0 }
        }
        .buttonStyle(.plain)
        .disabled(coordinator.activeImportJob != nil)
        .fileImporter(
            isPresented: $isShowingVideoImporter,
            allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]
        ) { result in
            switch result {
            case .success(let url):
                onRequestReplaceVideo(url)
            case .failure(let error):
                coordinator.errorAlertItem = error
            }
        }
        .onAssetDrop(
            acceptedTypes: [.movie, .mpeg4Movie, .quickTimeMovie],
            allowedExtensions: ["mov", "mp4", "m4v"],
            perform: { url in
                onRequestReplaceVideo(url)
            },
            onError: { error in
                coordinator.errorAlertItem = error
            }
        )
    }
}

private struct LoopingVideoPlayerView: NSViewRepresentable {
    let url: URL
    let revision: Int

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspectFill

        let queuePlayer = AVQueuePlayer()
        queuePlayer.volume = 0
        queuePlayer.isMuted = true
        view.player = queuePlayer

        configurePlayer(queuePlayer, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        guard let queuePlayer = nsView.player as? AVQueuePlayer else { return }
        if context.coordinator.loadedURL != url || context.coordinator.loadedRevision != revision {
            configurePlayer(queuePlayer, coordinator: context.coordinator)
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.looper?.disableLooping()
        coordinator.looper = nil
        coordinator.loadedURL = nil
        coordinator.loadedRevision = nil
        if let queuePlayer = nsView.player as? AVQueuePlayer {
            queuePlayer.pause()
            queuePlayer.removeAllItems()
        }
        nsView.player = nil
    }

    private func configurePlayer(_ queuePlayer: AVQueuePlayer, coordinator: Coordinator) {
        coordinator.looper?.disableLooping()
        coordinator.looper = nil
        queuePlayer.removeAllItems()

        let item = AVPlayerItem(url: url)
        let looper = AVPlayerLooper(player: queuePlayer, templateItem: item)
        coordinator.looper = looper
        coordinator.loadedURL = url
        coordinator.loadedRevision = revision
        queuePlayer.play()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var looper: AVPlayerLooper?
        var loadedURL: URL?
        var loadedRevision: Int?
    }
}

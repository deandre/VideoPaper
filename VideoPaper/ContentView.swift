//
//  ContentView.swift
//  VideoPaper
//

import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var coordinator: WallpaperCoordinator
    @State private var isPresentingInspector = true
    @State private var inspectedWallpaperID: UUID?
    @State private var isShowingVideoPicker = false
    @State private var isShowingYouTubeSheet = false
    @State private var pendingImportRequest: ImportVideoRequest?
    @State private var activeDragger: CustomWallpaper?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if coordinator.isDriftDetected {
                    driftBanner
                }
                if let job = coordinator.activeImportJob {
                    importProgressBar(job: job)
                }

                Group {
                    if !coordinator.isLoaded {
                        ProgressView("Loading Wallpapers…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if coordinator.sortedWallpapers.isEmpty {
                        emptyStateView
                    } else {
                        wallpaperGridView
                    }
                }
            }
            .onAssetDrop(
                acceptedTypes: [.movie, .mpeg4Movie, .quickTimeMovie],
                allowedExtensions: ["mov", "mp4", "m4v"],
                perform: { url in
                    presentImportSheet(for: url)
                },
                onError: { error in
                    coordinator.errorAlertItem = error
                }
            )
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Menu {
                        Button {
                            isShowingVideoPicker = true
                        } label: {
                            Label("Import Video File…", systemImage: "film")
                        }

                        Button {
                            isShowingYouTubeSheet = true
                        } label: {
                            Label("Import from YouTube…", systemImage: "link")
                        }
                    } label: {
                        Label("Add Wallpaper", systemImage: "plus")
                    }
                    .disabled(coordinator.activeImportJob != nil)
                    .help("Import a local video file or YouTube link")
                }

                ToolbarItem(placement: .automatic) {
                    Button {
                        Task { await coordinator.resyncAllToSystem() }
                    } label: {
                        Label("Re-sync", systemImage: "arrow.triangle.2.circlepath")
                            .labelStyle(.titleAndIcon)
                    }
                    .disabled(coordinator.isSyncing || coordinator.activeImportJob != nil)
                    .help("Re-sync custom wallpapers to System Settings")
                }

                ToolbarItem(placement: .automatic) {
                    Button {
                        coordinator.openWallpaperSettings()
                    } label: {
                        Label("Wallpaper Settings", systemImage: "photo.on.rectangle")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("Open System Settings > Wallpaper")
                }

                ToolbarItem(placement: .automatic) {
                    Button {
                        isPresentingInspector.toggle()
                    } label: {
                        Label("\(isPresentingInspector ? "Hide" : "Show") Inspector", systemImage: "sidebar.right")
                    }
                    .labelStyle(.iconOnly)
                }
            }
            .inspector(isPresented: $isPresentingInspector) {
                inspectorView
                    .inspectorColumnWidth(min: 230, ideal: 260, max: 400)
            }
        }
        .fileImporter(
            isPresented: $isShowingVideoPicker,
            allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]
        ) { result in
            switch result {
            case .success(let url):
                presentImportSheet(for: url)
            case .failure(let error):
                coordinator.errorAlertItem = error
            }
        }
        .sheet(item: $pendingImportRequest) { request in
            ImportVideoSheet(request: request, coordinator: coordinator) { name, preset, timeRange, autoCrop in
                coordinator.startImport(
                    sourceURL: request.sourceURL,
                    name: name,
                    loopPreset: preset,
                    timeRange: timeRange,
                    autoCropBlackBars: autoCrop,
                    replacingWallpaperID: request.replacingWallpaperID
                ) { newID in
                    withAnimation {
                        inspectedWallpaperID = newID
                        isPresentingInspector = true
                    }
                }
            }
        }
        .sheet(isPresented: $isShowingYouTubeSheet) {
            ImportYouTubeSheet(coordinator: coordinator) { url, metadata, name, quality, trimRange, loopPreset, keepSource, autoCrop in
                coordinator.startYouTubeImport(
                    url: url,
                    metadata: metadata,
                    name: name,
                    qualityPreset: quality,
                    timeRange: trimRange,
                    loopPreset: loopPreset,
                    keepSourceFile: keepSource,
                    autoCropBlackBars: autoCrop
                ) { newID in
                    withAnimation {
                        inspectedWallpaperID = newID
                        isPresentingInspector = true
                    }
                }
            }
        }
        .alert(for: $coordinator.errorAlertItem)
        .task {
            await coordinator.loadIfNeeded()
        }
        .environment(coordinator)
    }

    private var driftBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text("macOS updated its wallpaper manifest. Re-sync to restore your custom wallpapers in System Settings.")
                .font(.callout)
            Spacer()
            Button("Re-sync Now") {
                Task { await coordinator.resyncAllToSystem() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func importProgressBar(job: ActiveImportJob) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(job.title) — \(job.stage)")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer()
                    Text("\(Int((job.progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: job.progress, total: 1.0)
                    .progressViewStyle(.linear)
            }
            Button("Cancel", role: .cancel) {
                coordinator.cancelActiveImport()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("No Custom Wallpapers")
                .font(.title3.weight(.medium))
            Text("Drop a .mp4, .mov, or .m4v video here, or press + to import one.")
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("Add Video File") {
                    isShowingVideoPicker = true
                }
                .buttonStyle(.borderedProminent)

                Button("Import from YouTube") {
                    isShowingYouTubeSheet = true
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var wallpaperGridView: some View {
        ScrollView {
            LazyVGrid(columns: [.init(.adaptive(minimum: 150, maximum: 150))], alignment: .leading, spacing: 16) {
                ReorderableForEach(coordinator.sortedWallpapers, active: $activeDragger) { wallpaper in
                    Button {
                        withAnimation {
                            inspectedWallpaperID = wallpaper.id
                            isPresentingInspector = true
                        }
                    } label: {
                        VStack(spacing: 6) {
                            Group {
                                if let thumbnail = coordinator.thumbnailCache[wallpaper.id] {
                                    Image(nsImage: thumbnail)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else {
                                    Rectangle()
                                        .fill(.quaternary)
                                        .overlay {
                                            Image(systemName: "film")
                                                .foregroundStyle(.secondary)
                                        }
                                }
                            }
                            .frame(width: 150, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                            .overlay(alignment: .topLeading) {
                                if coordinator.activeDesktopWallpaper?.id == wallpaper.id {
                                    Label(
                                        coordinator.isDesktopActivelyPlaying ? "Live" : "Paused",
                                        systemImage: coordinator.isDesktopActivelyPlaying ? "play.fill" : "pause.fill"
                                    )
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .foregroundStyle(.white)
                                    .background(
                                        coordinator.isDesktopActivelyPlaying ? Color.accentColor : Color.secondary,
                                        in: Capsule()
                                    )
                                    .padding(8)
                                }
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .stroke(inspectedWallpaperID == wallpaper.id ? Color.accentColor : .clear, lineWidth: 3)
                            )

                            Text(wallpaper.name)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .buttonStyle(.plain)
                } moveAction: { from, to in
                    coordinator.reorderWallpapers(from: from, to: to)
                }
                .onChange(of: activeDragger) { oldValue, newValue in
                    guard oldValue != nil, newValue == nil else { return }
                    Task { await coordinator.commitReorder() }
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private var inspectorView: some View {
        if let inspectedWallpaperID,
           let wallpaper = coordinator.wallpapers.first(where: { $0.id == inspectedWallpaperID }) {
            WallpaperDetailView(
                wallpaper: wallpaper,
                onRequestReplaceVideo: { url in
                    pendingImportRequest = ImportVideoRequest(
                        sourceURL: url,
                        replacingWallpaperID: wallpaper.id,
                        initialName: wallpaper.name
                    )
                },
                onDelete: {
                    self.inspectedWallpaperID = nil
                    Task { await coordinator.deleteWallpaper(id: wallpaper.id) }
                }
            )
        } else {
            Text("Select a Wallpaper")
                .foregroundStyle(.secondary)
        }
    }

    private func presentImportSheet(for url: URL) {
        guard coordinator.activeImportJob == nil else { return }
        pendingImportRequest = ImportVideoRequest(
            sourceURL: url,
            replacingWallpaperID: nil,
            initialName: url.absoluteString.readableFileName ?? ""
        )
    }
}

#Preview {
    ContentView(coordinator: WallpaperCoordinator())
}

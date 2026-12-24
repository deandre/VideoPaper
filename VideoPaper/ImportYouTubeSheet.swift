//
//  ImportYouTubeSheet.swift
//  VideoPaper
//

import SwiftUI
import AppKit
import CoreMedia
import CoreGraphics
import UniformTypeIdentifiers

struct ImportYouTubeSheet: View {
    let coordinator: WallpaperCoordinator
    let onConfirm: (URL, YouTubeVideoMetadata, String, YouTubeQualityPreset, CMTimeRange?, LoopPaddingPreset, Bool, Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var name = ""
    @State private var qualityPreset: YouTubeQualityPreset = .p2160
    @State private var loopPreset: LoopPaddingPreset = .fiveMinutes
    @State private var keepSourceFile = true
    @State private var autoCropBlackBars = true

    @State private var hasYtDlp = false
    @State private var isFetching = false
    @State private var metadata: YouTubeVideoMetadata?
    @State private var validatedURL: URL?
    @State private var errorMessage: String?
    @State private var fetchTask: Task<Void, Never>?

    // Visual trimmer state
    @State private var startSeconds: Double = 0
    @State private var endSeconds: Double = 0
    @State private var recommendation: TrimSelection?
    @State private var storyboardResult: StoryboardLoadResult?
    @State private var isLoadingStoryboard = false
    @State private var activeScrubTime: Double?

    @State private var isShowingCookiesFilePicker = false
    @State private var cookieMode: CookiePickerMode = .none
    @State private var availableBrowsers: [(id: String, label: String)] = []

    private enum CookiePickerMode: Hashable {
        case none
        case browser(String)
        case cookiesFile
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Import from YouTube")
                        .font(.headline)

                    if !hasYtDlp {
                        missingYtDlpBanner
                    }

                    urlInputSection
                    cookiesSection

                    if isFetching {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Fetching video metadata…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if let metadata {
                        previewAndTrimmerSection(metadata: metadata)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Wallpaper Name")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            TextField("Wallpaper Name", text: $name)
                                .textFieldStyle(.roundedBorder)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Max Quality")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Picker("Max Quality", selection: $qualityPreset) {
                                ForEach(YouTubeQualityPreset.allCases) { preset in
                                    Text(preset.label).tag(preset)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Loop Padding")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Picker("Loop Padding", selection: $loopPreset) {
                                ForEach(LoopPaddingPreset.allCases) { preset in
                                    Text(preset.label).tag(preset)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }

                        Toggle("Auto-crop black bars", isOn: $autoCropBlackBars)
                            .font(.callout)

                        Toggle("Keep downloaded source in ~/VideoPaper/sources/", isOn: $keepSourceFile)
                            .font(.callout)
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    fetchTask?.cancel()
                    dismiss()
                }
                Button("Download & Import") {
                    confirmImport()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!hasYtDlp || metadata == nil || validatedURL == nil || isFetching)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 540)
        .frame(maxHeight: 680)
        .onAppear {
            hasYtDlp = coordinator.isYtDlpAvailable()
            availableBrowsers = YouTubeCookieSource.discoverInstalledBrowsers()
            switch coordinator.youTubeCookieSource {
            case .none: cookieMode = .none
            case .browser(let name): cookieMode = .browser(name)
            case .cookiesFile: cookieMode = .cookiesFile
            }
        }
        .onDisappear {
            fetchTask?.cancel()
        }
        .task(id: metadata?.id) {
            guard let metadata, let spec = metadata.storyboard else {
                storyboardResult = nil
                isLoadingStoryboard = false
                return
            }
            isLoadingStoryboard = true
            let loaded = await YouTubeStoryboardLoader.load(spec: spec, totalDuration: metadata.durationSeconds)
            if !Task.isCancelled {
                storyboardResult = loaded
                isLoadingStoryboard = false
            }
        }
        .fileImporter(
            isPresented: $isShowingCookiesFilePicker,
            allowedContentTypes: [.plainText, .data]
        ) { result in
            switch result {
            case .success(let url):
                coordinator.setYouTubeCookieSource(.cookiesFile(url.path))
                cookieMode = .cookiesFile
            case .failure:
                if case .cookiesFile = coordinator.youTubeCookieSource {
                    // keep previous
                } else {
                    cookieMode = .none
                }
            }
        }
    }

    private var missingYtDlpBanner: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("yt-dlp is required for YouTube imports", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.subheadline.weight(.medium))
                Text("Install it in Terminal with Homebrew:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text("brew install yt-dlp")
                        .font(.caption.monospaced())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("brew install yt-dlp", forType: .string)
                    }
                    .controlSize(.small)
                    Button("Check Again") {
                        hasYtDlp = coordinator.isYtDlpAvailable()
                    }
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var urlInputSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("YouTube URL")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("https://www.youtube.com/watch?v=...", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!hasYtDlp)
                    .onSubmit {
                        fetchMetadata()
                    }
                    .onChange(of: urlText) { _, _ in
                        fetchTask?.cancel()
                        metadata = nil
                        validatedURL = nil
                        storyboardResult = nil
                        recommendation = nil
                        errorMessage = nil
                    }

                Button("Fetch") {
                    fetchMetadata()
                }
                .disabled(!hasYtDlp || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isFetching)
            }
        }
    }

    private var cookiesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Authentication (Cookies)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Picker("Cookies", selection: $cookieMode) {
                    Text("None").tag(CookiePickerMode.none)
                    ForEach(availableBrowsers, id: \.id) { browser in
                        Text(browser.label).tag(CookiePickerMode.browser(browser.id))
                    }
                    Text("cookies.txt File…").tag(CookiePickerMode.cookiesFile)
                }
                .labelsHidden()
                .onChange(of: cookieMode) { _, newMode in
                    switch newMode {
                    case .none:
                        coordinator.setYouTubeCookieSource(.none)
                    case .browser(let name):
                        coordinator.setYouTubeCookieSource(.browser(name))
                    case .cookiesFile:
                        if case .cookiesFile = coordinator.youTubeCookieSource {
                            // Keep existing file
                        } else {
                            isShowingCookiesFilePicker = true
                        }
                    }
                }

                if case .cookiesFile(let path) = coordinator.youTubeCookieSource {
                    Text(URL(fileURLWithPath: path).lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") {
                        isShowingCookiesFilePicker = true
                    }
                    .controlSize(.small)
                }
            }
            Text("Click \"Always Allow\" if macOS prompts for Keychain access to your browser's Safe Storage.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func previewAndTrimmerSection(metadata: YouTubeVideoMetadata) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                // Scrubbed storyboard preview (or fetched thumbnail fallback)
                ZStack(alignment: .bottomLeading) {
                    Group {
                        if let scrubTime = activeScrubTime ?? Optional(startSeconds),
                           let frame = storyboardResult?.frame(at: scrubTime) {
                            Image(decorative: frame, scale: 1.0)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                        } else if let thumbURL = metadata.thumbnailURL {
                            AsyncImage(url: thumbURL) { phase in
                                if let image = phase.image {
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                } else {
                                    Color.black
                                }
                            }
                        } else {
                            Color.black
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 165)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    HStack(spacing: 10) {
                        Text(metadata.title)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        if let maxH = metadata.maxAvailableHeight {
                            Text("Up to \(maxH)p")
                                .font(.caption2)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .bottom, endPoint: .top))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                VisualTrimmerView(
                    duration: metadata.durationSeconds,
                    filmstripFrames: storyboardResult?.filmstripFrames ?? [],
                    heatmap: metadata.heatmap,
                    recommendation: recommendation,
                    playheadSeconds: activeScrubTime,
                    startSeconds: $startSeconds,
                    endSeconds: $endSeconds,
                    onScrubChange: { activeScrubTime = $0 }
                )

                if isLoadingStoryboard {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Loading preview filmstrip…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func fetchMetadata() {
        fetchTask?.cancel()
        errorMessage = nil
        metadata = nil
        validatedURL = nil
        storyboardResult = nil
        recommendation = nil

        let parsedURL: URL
        do {
            parsedURL = try YouTubeDownloadService.validateYouTubeURL(urlText)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        isFetching = true
        fetchTask = Task {
            do {
                let info = try await coordinator.fetchYouTubeMetadata(for: parsedURL)
                guard !Task.isCancelled else { return }
                let rec = SmartTrimRecommender.recommendFromHeatmap(info.heatmap, duration: info.durationSeconds)
                self.validatedURL = parsedURL
                self.metadata = info
                self.name = info.title
                self.recommendation = rec
                self.startSeconds = rec.startSeconds
                self.endSeconds = rec.endSeconds
                self.isFetching = false
            } catch is CancellationError {
                self.isFetching = false
            } catch {
                self.errorMessage = error.localizedDescription
                self.isFetching = false
            }
        }
    }

    private func confirmImport() {
        guard let metadata, let validatedURL else { return }
        let selection = TrimSelection(startSeconds: startSeconds, endSeconds: endSeconds, reason: nil)
        let trimRange = selection.cmTimeRange(totalDuration: metadata.durationSeconds)
        onConfirm(validatedURL, metadata, name, qualityPreset, trimRange, loopPreset, keepSourceFile, autoCropBlackBars)
        dismiss()
    }
}

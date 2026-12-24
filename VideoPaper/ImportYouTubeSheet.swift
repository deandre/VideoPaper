//
//  ImportYouTubeSheet.swift
//  VideoPaper
//

import SwiftUI
import AppKit
import CoreMedia
import UniformTypeIdentifiers

struct ImportYouTubeSheet: View {
    let coordinator: WallpaperCoordinator
    let onConfirm: (URL, YouTubeVideoMetadata, String, YouTubeQualityPreset, CMTimeRange?, LoopPaddingPreset, Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var name = ""
    @State private var qualityPreset: YouTubeQualityPreset = .p2160
    @State private var loopPreset: LoopPaddingPreset = .fiveMinutes
    @State private var trimStartText = ""
    @State private var trimEndText = ""
    @State private var keepSourceFile = true

    @State private var hasYtDlp = false
    @State private var isFetching = false
    @State private var metadata: YouTubeVideoMetadata?
    @State private var validatedURL: URL?
    @State private var errorMessage: String?
    @State private var fetchTask: Task<Void, Never>?
    @State private var isShowingCookiesFilePicker = false
    @State private var cookieMode: CookiePickerMode = .none
    @State private var availableBrowsers: [(id: String, label: String)] = []

    private enum CookiePickerMode: Hashable {
        case none
        case browser(String)
        case cookiesFile
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import from YouTube")
                .font(.headline)

            if !hasYtDlp {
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
                            errorMessage = nil
                        }

                    Button("Fetch") {
                        fetchMetadata()
                    }
                    .disabled(!hasYtDlp || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isFetching)
                }
            }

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
                GroupBox {
                    HStack(spacing: 12) {
                        if let thumbURL = metadata.thumbnailURL {
                            AsyncImage(url: thumbURL) { phase in
                                if let image = phase.image {
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else {
                                    Color.secondary.opacity(0.2)
                                }
                            }
                            .frame(width: 96, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(metadata.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            HStack(spacing: 10) {
                                Label(formatDuration(metadata.durationSeconds), systemImage: "clock")
                                if let maxH = metadata.maxAvailableHeight {
                                    Label("Up to \(maxH)p", systemImage: "sparkles.tv")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }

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
                    Text("Optional Trim (mm:ss)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField("Start (0:00)", text: $trimStartText)
                            .textFieldStyle(.roundedBorder)
                        Text("to")
                            .foregroundStyle(.secondary)
                        TextField("End (\(formatDuration(metadata.durationSeconds)))", text: $trimEndText)
                            .textFieldStyle(.roundedBorder)
                    }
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

                Toggle("Keep downloaded source in ~/VideoPaper/sources/", isOn: $keepSourceFile)
                    .font(.callout)
            }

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
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            hasYtDlp = coordinator.isYtDlpAvailable()
            availableBrowsers = YouTubeCookieSource.discoverInstalledBrowsers()
            switch coordinator.youTubeCookieSource {
            case .none: cookieMode = .none
            case .browser(let name): cookieMode = .browser(name)
            case .cookiesFile: cookieMode = .cookiesFile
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
        .onDisappear {
            fetchTask?.cancel()
        }
    }

    private func fetchMetadata() {
        fetchTask?.cancel()
        errorMessage = nil
        metadata = nil
        validatedURL = nil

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
                self.validatedURL = parsedURL
                self.metadata = info
                self.name = info.title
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
        do {
            let trimRange = try YouTubeDownloadService.buildTimeRange(
                startText: trimStartText,
                endText: trimEndText,
                totalDuration: metadata.durationSeconds
            )
            onConfirm(validatedURL, metadata, name, qualityPreset, trimRange, loopPreset, keepSourceFile)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

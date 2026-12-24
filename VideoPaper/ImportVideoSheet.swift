//
//  ImportVideoSheet.swift
//  VideoPaper
//

import SwiftUI
import CoreMedia
import CoreGraphics

struct ImportVideoRequest: Identifiable {
    let id = UUID()
    let sourceURL: URL
    let replacingWallpaperID: UUID?
    let initialName: String
}

struct ImportVideoSheet: View {
    let request: ImportVideoRequest
    let coordinator: WallpaperCoordinator
    let onConfirm: (String, LoopPaddingPreset, CMTimeRange?, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var loopPreset: LoopPaddingPreset = .fiveMinutes
    @State private var autoCropBlackBars = true
    @State private var report: VideoCompatibilityReport?
    @State private var inspectionError: String?

    // Visual trimmer state
    @State private var analysis: LocalVideoAnalysis?
    @State private var startSeconds: Double = 0
    @State private var endSeconds: Double = 0
    @State private var activeScrubTime: Double?
    @State private var playheadSeconds: Double = 0

    init(
        request: ImportVideoRequest,
        coordinator: WallpaperCoordinator,
        onConfirm: @escaping (String, LoopPaddingPreset, CMTimeRange?, Bool) -> Void
    ) {
        self.request = request
        self.coordinator = coordinator
        self.onConfirm = onConfirm
        self._name = State(initialValue: request.initialName)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(request.replacingWallpaperID == nil ? "Add Video Wallpaper" : "Replace Video")
                        .font(.headline)

                    if request.replacingWallpaperID == nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Name")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            TextField("Wallpaper Name", text: $name)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            if let report {
                                LocalTrimPreviewPlayer(
                                    url: request.sourceURL,
                                    startSeconds: startSeconds,
                                    endSeconds: endSeconds,
                                    scrubTime: activeScrubTime,
                                    onPlayheadUpdate: { playheadSeconds = $0 }
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: 165)
                                .clipShape(RoundedRectangle(cornerRadius: 8))

                                VisualTrimmerView(
                                    duration: report.durationSeconds,
                                    filmstripFrames: analysis?.filmstripFrames ?? [],
                                    heatmap: [],
                                    recommendation: analysis?.recommendation,
                                    playheadSeconds: activeScrubTime ?? playheadSeconds,
                                    startSeconds: $startSeconds,
                                    endSeconds: $endSeconds,
                                    onScrubChange: { activeScrubTime = $0 }
                                )

                                Divider()

                                HStack(spacing: 12) {
                                    Label("\(report.width)×\(report.height)", systemImage: "aspectratio")
                                    Label(formatDuration(report.durationSeconds), systemImage: "clock")
                                    Label(String(format: "%.0f fps", max(1, report.nominalFPS)), systemImage: "speedometer")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)

                                let selection = TrimSelection(startSeconds: startSeconds, endSeconds: endSeconds, reason: nil)
                                let trimRange = selection.cmTimeRange(totalDuration: report.durationSeconds)
                                let effectiveDuration = trimRange.map { CMTimeGetSeconds($0.duration) } ?? report.durationSeconds

                                if report.needsEncoding(for: loopPreset, hasTrimRange: trimRange != nil) {
                                    let loops = loopPreset.loopCount(for: effectiveDuration)
                                    let targetDur = effectiveDuration * Double(loops)
                                    Label(
                                        loops > 1
                                            ? "Will encode to 10-bit temporal HEVC (\(loops)× loop → \(formatDuration(targetDur)))"
                                            : "Will encode to 10-bit temporal HEVC for lock/unlock stability",
                                        systemImage: "sparkles"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                                } else {
                                    Label("Already 10-bit temporal HEVC — will import without re-encoding", systemImage: "checkmark.seal.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            } else if let inspectionError {
                                Label(inspectionError, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            } else {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Inspecting video & building filmstrip…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 80)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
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

                        Text("macOS aerials are 5–8 minutes long. Padding short clips prevents loop-boundary freezes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("Auto-crop black bars", isOn: $autoCropBlackBars)
                        .font(.callout)
                }
                .padding(20)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button(request.replacingWallpaperID == nil ? "Import" : "Replace") {
                    confirmImport()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(report == nil || inspectionError != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520)
        .frame(maxHeight: 680)
        .task(id: request.id) {
            do {
                let inspected = try await coordinator.inspectVideo(at: request.sourceURL)
                guard !Task.isCancelled else { return }
                self.report = inspected
                self.startSeconds = 0
                self.endSeconds = inspected.durationSeconds

                if let analyzed = try? await LocalVideoAnalyzer.analyze(url: request.sourceURL),
                   !Task.isCancelled {
                    self.analysis = analyzed
                    // Preserve zero-re-encode fast path when already compatible HEVC has no dark edges
                    if !inspected.isFullyCompatible || analyzed.hasDarkEdges {
                        self.startSeconds = analyzed.recommendation.startSeconds
                        self.endSeconds = analyzed.recommendation.endSeconds
                    }
                }
            } catch {
                self.inspectionError = error.localizedDescription
            }
        }
    }

    private func confirmImport() {
        guard let report else { return }
        let selection = TrimSelection(startSeconds: startSeconds, endSeconds: endSeconds, reason: nil)
        let trimRange = selection.cmTimeRange(totalDuration: report.durationSeconds)
        onConfirm(name, loopPreset, trimRange, autoCropBlackBars)
        dismiss()
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

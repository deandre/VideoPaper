//
//  ImportVideoSheet.swift
//  VideoPaper
//

import SwiftUI

struct ImportVideoRequest: Identifiable {
    let id = UUID()
    let sourceURL: URL
    let replacingWallpaperID: UUID?
    let initialName: String
}

struct ImportVideoSheet: View {
    let request: ImportVideoRequest
    let coordinator: WallpaperCoordinator
    let onConfirm: (String, LoopPaddingPreset) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var loopPreset: LoopPaddingPreset = .fiveMinutes
    @State private var report: VideoCompatibilityReport?
    @State private var inspectionError: String?

    init(
        request: ImportVideoRequest,
        coordinator: WallpaperCoordinator,
        onConfirm: @escaping (String, LoopPaddingPreset) -> Void
    ) {
        self.request = request
        self.coordinator = coordinator
        self.onConfirm = onConfirm
        self._name = State(initialValue: request.initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "film")
                            .foregroundStyle(.secondary)
                        Text(request.sourceURL.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if let report {
                        HStack(spacing: 12) {
                            Label("\(report.width)×\(report.height)", systemImage: "aspectratio")
                            Label(formatDuration(report.durationSeconds), systemImage: "clock")
                            Label(String(format: "%.0f fps", max(1, report.nominalFPS)), systemImage: "speedometer")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if report.needsEncoding(for: loopPreset) {
                            let loops = loopPreset.loopCount(for: report.durationSeconds)
                            let targetDur = report.durationSeconds * Double(loops)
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
                            Text("Inspecting video…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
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

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button(request.replacingWallpaperID == nil ? "Import" : "Replace") {
                    onConfirm(name, loopPreset)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(report == nil || inspectionError != nil)
            }
        }
        .padding(20)
        .frame(width: 440)
        .task {
            do {
                self.report = try await coordinator.inspectVideo(at: request.sourceURL)
            } catch {
                self.inspectionError = error.localizedDescription
            }
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

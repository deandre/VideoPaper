//
//  VisualTrimmerView.swift
//  VideoPaper
//

import SwiftUI
import CoreGraphics

struct VisualTrimmerView: View {
    let duration: Double
    let filmstripFrames: [CGImage]
    let heatmap: [HeatmapPoint]
    let recommendation: TrimSelection?
    let playheadSeconds: Double?

    @Binding var startSeconds: Double
    @Binding var endSeconds: Double
    var onScrubChange: ((Double?) -> Void)? = nil

    @State private var dragAnchor: (start: Double, end: Double)?

    private let trackHeight: CGFloat = 52
    private let handleWidth: CGFloat = 12

    private var safeDuration: Double {
        (duration.isFinite && duration > 0) ? duration : 1.0
    }

    private var effectiveMinSelection: Double {
        min(1.0, max(0.5, safeDuration))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let trackWidth = max(1, geo.size.width)
                let startRatio = CGFloat(max(0, min(1, startSeconds / safeDuration)))
                let endRatio = CGFloat(max(startRatio, min(1, endSeconds / safeDuration)))
                let startX = startRatio * trackWidth
                let endX = endRatio * trackWidth
                let selectionWidth = max(2, endX - startX)

                ZStack(alignment: .leading) {
                    // 1. Filmstrip background (or neutral bar while loading / no storyboard)
                    filmstripLayer
                        .frame(width: trackWidth, height: trackHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                    // 2. Optional YouTube "Most Replayed" heatmap sparkline
                    if !heatmap.isEmpty {
                        heatmapOverlay(width: trackWidth, height: trackHeight)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .allowsHitTesting(false)
                    }

                    // 3. Dimmed unselected regions
                    HStack(spacing: 0) {
                        Color.black.opacity(0.62)
                            .frame(width: max(0, startX))
                        Color.clear
                            .frame(width: selectionWidth)
                        Color.black.opacity(0.62)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(height: trackHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .allowsHitTesting(false)

                    // 4. Playhead indicator (for local live preview)
                    if let playheadSeconds, playheadSeconds >= startSeconds, playheadSeconds <= endSeconds {
                        let playX = CGFloat(max(0, min(1, playheadSeconds / safeDuration))) * trackWidth
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 2, height: trackHeight - 4)
                            .shadow(radius: 1)
                            .offset(x: playX - 1)
                            .allowsHitTesting(false)
                    }

                    // 5. Active selection frame + middle-body slide gesture
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, lineWidth: 2.5)
                        .background(Color.clear.contentShape(Rectangle()))
                        .frame(width: selectionWidth, height: trackHeight)
                        .offset(x: startX)
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .named("trimmerTrack"))
                                .onChanged { value in
                                    guard selectionWidth > 24 else { return }
                                    let anchor = dragAnchor ?? (startSeconds, endSeconds)
                                    if dragAnchor == nil { dragAnchor = anchor }
                                    let span = anchor.end - anchor.start
                                    let deltaSec = (Double(value.translation.width) / Double(trackWidth)) * safeDuration
                                    let newStart = snapHalfSecond(max(0, min(safeDuration - span, anchor.start + deltaSec)))
                                    let newEnd = min(safeDuration, newStart + span)
                                    startSeconds = newStart
                                    endSeconds = newEnd
                                    onScrubChange?(newStart)
                                }
                                .onEnded { _ in
                                    dragAnchor = nil
                                    onScrubChange?(nil)
                                }
                        )

                    // 6. Left handle (trailing-edge aligned to startX)
                    trimHandle(isLeft: true)
                        .offset(x: max(0, min(trackWidth - handleWidth, startX - handleWidth / 2)))
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("trimmerTrack"))
                                .onChanged { value in
                                    let anchor = dragAnchor ?? (startSeconds, endSeconds)
                                    if dragAnchor == nil { dragAnchor = anchor }
                                    let deltaSec = (Double(value.translation.width) / Double(trackWidth)) * safeDuration
                                    let maxAllowed = max(0, anchor.end - effectiveMinSelection)
                                    let clamped = max(0, min(maxAllowed, anchor.start + deltaSec))
                                    let snapped = clamped <= 0.1 ? 0 : snapHalfSecond(clamped)
                                    startSeconds = min(snapped, maxAllowed)
                                    onScrubChange?(startSeconds)
                                }
                                .onEnded { _ in
                                    dragAnchor = nil
                                    onScrubChange?(nil)
                                }
                        )

                    // 7. Right handle (leading-edge aligned to endX)
                    trimHandle(isLeft: false)
                        .offset(x: max(0, min(trackWidth - handleWidth, endX - handleWidth / 2)))
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("trimmerTrack"))
                                .onChanged { value in
                                    let anchor = dragAnchor ?? (startSeconds, endSeconds)
                                    if dragAnchor == nil { dragAnchor = anchor }
                                    let deltaSec = (Double(value.translation.width) / Double(trackWidth)) * safeDuration
                                    let minAllowed = min(safeDuration, anchor.start + effectiveMinSelection)
                                    let clamped = max(minAllowed, min(safeDuration, anchor.end + deltaSec))
                                    let snapped = (safeDuration - clamped) <= 0.1 ? safeDuration : snapHalfSecond(clamped)
                                    endSeconds = max(snapped, minAllowed)
                                    onScrubChange?(endSeconds)
                                }
                                .onEnded { _ in
                                    dragAnchor = nil
                                    onScrubChange?(nil)
                                }
                        )
                }
            }
            .frame(height: trackHeight)
            .coordinateSpace(name: "trimmerTrack")

            // Readout + quick action buttons
            HStack(spacing: 8) {
                Text("\(formatTime(startSeconds)) → \(formatTime(endSeconds))")
                    .font(.caption.monospacedDigit().weight(.medium))

                Text("(\(formatDurationShort(max(0, endSeconds - startSeconds))))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                if let reason = recommendation?.reason, isMatchingRecommendation {
                    Text(reason)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }

                Spacer()

                if let recommendation {
                    Button("Recommended") {
                        startSeconds = recommendation.startSeconds
                        endSeconds = recommendation.endSeconds
                    }
                    .controlSize(.small)
                    .disabled(isMatchingRecommendation)
                }

                Button("Full Video") {
                    startSeconds = 0
                    endSeconds = safeDuration
                }
                .controlSize(.small)
                .disabled(startSeconds <= 0.1 && (safeDuration - endSeconds) <= 0.1)
            }
        }
    }

    private var isMatchingRecommendation: Bool {
        guard let rec = recommendation else { return false }
        return abs(startSeconds - rec.startSeconds) < 0.25 && abs(endSeconds - rec.endSeconds) < 0.25
    }

    @ViewBuilder
    private var filmstripLayer: some View {
        if filmstripFrames.isEmpty {
            LinearGradient(
                colors: [Color.secondary.opacity(0.22), Color.secondary.opacity(0.12)],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            HStack(spacing: 0) {
                ForEach(Array(filmstripFrames.enumerated()), id: \.offset) { _, cgImage in
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        }
    }

    private func heatmapOverlay(width: CGFloat, height: CGFloat) -> some View {
        let maxVal = max(0.001, heatmap.map(\.value).max() ?? 1.0)
        return Path { path in
            path.move(to: CGPoint(x: 0, y: height))
            for pt in heatmap {
                let mid = (pt.startTime + pt.endTime) / 2.0
                let x = CGFloat(max(0, min(1, mid / safeDuration))) * width
                let normalized = CGFloat(max(0, min(1, pt.value / maxVal)))
                let y = height - (normalized * height * 0.42)
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: width, y: height))
            path.closeSubpath()
        }
        .fill(Color.white.opacity(0.28))
    }

    private func trimHandle(isLeft: Bool) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Color.accentColor)
            .frame(width: handleWidth, height: trackHeight)
            .overlay {
                Image(systemName: isLeft ? "chevron.compact.left" : "chevron.compact.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
            }
            .shadow(color: .black.opacity(0.35), radius: 2)
    }

    private func snapHalfSecond(_ value: Double) -> Double {
        (value * 2.0).rounded() / 2.0
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private func formatDurationShort(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

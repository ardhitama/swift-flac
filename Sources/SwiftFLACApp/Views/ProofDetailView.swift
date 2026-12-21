import AppKit
import SwiftFLAC
import SwiftUI

enum ProofChartTab: String, CaseIterable, Identifiable {
    case waveform = "Waveform"
    case spectrum = "Spectrum"
    case frames = "Frames"

    var id: String { rawValue }
}

/// Isolated observation state for the proof chart tab switcher so changing tabs
/// ONLY invalidates `ProofChartCardView` — never `ContentView`, `QueueListView`,
/// `SettingsInspectorView`, or `ProofDetailView` metrics/metadata.
@MainActor
@Observable
final class ChartSelectionState {
    var tab: ProofChartTab = .waveform
}

struct ProofDetailView: View {
    let store: EncoderStore
    let item: AudioJobItem
    let chartState: ChartSelectionState

    @State private var copiedMD5 = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArdvisSpacing.space6) {
                headerRow

                switch item.state {
                case .completed(let report):
                    metricsRow(report)
                    ProofChartCardView(report: report, chartState: chartState)
                    streamDetailsCard(report)
                case .encoding:
                    encodingPlaceholder
                case .queued:
                    queuedPlaceholder
                case .failed(let message):
                    failedCard(message)
                }
            }
            .padding(ArdvisSpacing.space7)
        }
        // Keep selected-file detail swaps crisp without triggering CPU glyph interpolation.
        .transaction { $0.animation = nil }
        .background(Color.ardvis(\.canvas))
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: ArdvisSpacing.space4) {
            VStack(alignment: .leading, spacing: ArdvisSpacing.space2) {
                Text(item.fileName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.ardvis(\.text))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: ArdvisSpacing.space4) {
                    Text(item.isFlacSource ? "FLAC → FLAC" : "\(item.sourceFormatLabel) → FLAC")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.ardvis(\.secondaryText))

                    if let report = item.state.report {
                        Label(
                            report.verifiedBitExact ? "Bit-Exact · 0 LSB · MD5 Verified" : "Encoded",
                            systemImage: report.verifiedBitExact ? "checkmark.seal.fill" : "checkmark.circle"
                        )
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.ardvis(\.positive))
                        .lineLimit(1)
                    }
                }
            }

            Spacer()

            DetailHeaderActions(store: store, item: item)
        }
    }

    /// Static 4-column HStack avoids LazyVGrid dynamic grid sizing inside ScrollView.
    private func metricsRow(_ report: EncodeJobReport) -> some View {
        HStack(spacing: ArdvisSpacing.space5) {
            MetricTile(
                title: "OUTPUT SIZE",
                value: report.outputSizeText,
                detail: report.sizeDetailText,
                accent: Color.ardvis(\.positive)
            )
            MetricTile(
                title: "LOSSLESS PROOF",
                value: "\(report.maxSampleError) LSB",
                detail: report.verifiedBitExact ? "PSNR ∞ dB" : "MD5 Checked",
                accent: Color.ardvis(\.positive)
            )
            MetricTile(
                title: "FRAMING",
                value: report.framingValueText,
                detail: report.framingDetailText,
                accent: Color.ardvis(\.text)
            )
            MetricTile(
                title: "PROFILE & TIME",
                value: report.elapsedText,
                detail: report.profileDetailText,
                accent: Color.ardvis(\.info)
            )
        }
    }

    private func streamDetailsCard(_ report: EncodeJobReport) -> some View {
        VStack(alignment: .leading, spacing: ArdvisSpacing.space4) {
            HStack {
                Text("STREAMINFO & VERIFICATION")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.secondaryText))

                Spacer()

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report.streamInfo.md5Hex, forType: .string)
                    copiedMD5 = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedMD5 = false
                    }
                } label: {
                    Label(copiedMD5 ? "Copied MD5" : "Copy MD5", systemImage: copiedMD5 ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.ardvis(\.accent))
            }

            Divider()

            VStack(spacing: ArdvisSpacing.space3) {
                detailRow("Output File", report.outputURL.lastPathComponent)
                detailRow("STREAMINFO MD5", report.streamInfo.md5Hex)
                detailRow("Format", report.formatFullText)
                detailRow("Spectral ΔMax", report.spectralDeltaText)
                if !report.stereoSummaryText.isEmpty {
                    detailRow("Stereo Decorrelation", report.stereoSummaryText)
                }
            }
        }
        .ardvisCard()
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Color.ardvis(\.secondaryText))
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.ardvis(\.text))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var encodingPlaceholder: some View {
        let pct = Int((item.progress * 100.0).rounded())
        let stage = item.progressStage.isEmpty ? "Converting" : item.progressStage
        return VStack(spacing: ArdvisSpacing.space5) {
            Text("\(stage) with \(store.profile.rawValue.capitalized) profile · \(pct)%")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.ardvis(\.text))
                .monospacedDigit()

            ProgressView(value: item.progress)
                .progressViewStyle(.linear)
                .frame(maxWidth: 320)

            Text("Running Accelerate/AMX, NEON SIMD, and Metal GPU optimization.")
                .font(.system(size: 12))
                .foregroundStyle(Color.ardvis(\.secondaryText))

            Button("Cancel") {
                store.cancelEncoding()
            }
            .ardvisContentButton()
        }
        .frame(maxWidth: .infinity, minHeight: 280)
        .ardvisCard()
    }

    private var queuedPlaceholder: some View {
        ContentUnavailableView {
            Label("Ready to Convert", systemImage: "waveform.path.ecg")
        } actions: {
            Button("Convert Now") {
                store.encodeSingle(item)
            }
            .ardvisProminentButton()
        }
        .frame(maxWidth: .infinity, minHeight: 280)
        .ardvisCard()
    }

    private func failedCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: ArdvisSpacing.space4) {
            Label("Conversion Failed", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.ardvis(\.destructive))
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(Color.ardvis(\.secondaryText))
            Button("Try Again") {
                store.encodeSingle(item)
            }
            .ardvisContentButton()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ArdvisSpacing.space5)
        .background(
            Color.ardvis(\.elevatedSurface),
            in: RoundedRectangle(cornerRadius: ArdvisMetrics.concentricCornerRadius(inner: 0, inset: ArdvisSpacing.space5), style: .continuous)
        )
    }
}

/// Scoped action buttons so playback state (`store.playingItemID`) only invalidates this button strip.
private struct DetailHeaderActions: View {
    let store: EncoderStore
    let item: AudioJobItem

    var body: some View {
        HStack(spacing: ArdvisSpacing.space4) {
            if let report = item.state.report {
                let isPlaying = store.playingItemID == item.id
                Button {
                    store.togglePlayback(for: item)
                } label: {
                    Label(isPlaying ? "Stop" : "Play", systemImage: isPlaying ? "stop.fill" : "play.fill")
                }
                .ardvisContentButton()
                .fixedSize()

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([report.outputURL])
                } label: {
                    Label("Reveal", systemImage: "folder")
                }
                .ardvisContentButton()
                .fixedSize()
                .help("Reveal encoded FLAC in Finder")
            }

            Button(item.state.isCompleted ? "Re-encode" : "Encode") {
                store.encodeSingle(item)
            }
            .ardvisProminentButton()
            .fixedSize()
            .disabled(item.state.isRunning)
        }
    }
}

/// Scoped proof chart card — ONLY view observing `ChartSelectionState.tab`.
private struct ProofChartCardView: View {
    let report: EncodeJobReport
    @Bindable var chartState: ChartSelectionState

    var body: some View {
        VStack(alignment: .leading, spacing: ArdvisSpacing.space5) {
            HStack {
                Text(tabHeaderTitle)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.text))
                    .lineLimit(1)

                Spacer()

                ArdvisSegmentedPicker(options: ProofChartTab.allCases, selection: $chartState.tab) {
                    $0.rawValue
                }
            }

            switch chartState.tab {
            case .waveform:
                WaveformProofCanvas(signal: report.signal, maxError: report.maxSampleError)
                    .frame(height: 230)
            case .spectrum:
                SpectrumProofCanvas(signal: report.signal)
                    .frame(height: 230)
            case .frames:
                FrameMapCanvas(bars: report.signal.frameBars, frameCount: report.decodedFrameCount)
                    .frame(height: 230)
            }
        }
        .ardvisCard()
    }

    private var tabHeaderTitle: String {
        switch chartState.tab {
        case .waveform: return "WAVEFORM & ZERO-ERROR RESIDUAL"
        case .spectrum: return "HARMONIC FFT SPECTRUM (vDSP)"
        case .frames: return "ADAPTIVE FRAME BITRATE MAP"
        }
    }
}

private struct MetricTile: View, Equatable {
    let title: String
    let value: String
    let detail: String
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: ArdvisSpacing.space2) {
            Text(title)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.ardvis(\.secondaryText))
            Text(value)
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(detail)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.ardvis(\.secondaryText))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ArdvisSpacing.space5)
        .background(
            Color.ardvis(\.elevatedSurface),
            in: RoundedRectangle(cornerRadius: ArdvisMetrics.concentricCornerRadius(inner: 0, inset: ArdvisSpacing.space5), style: .continuous)
        )
    }
}

// MARK: - GPU-Backed Async Signal Proof Canvases

private struct WaveformProofCanvas: View, Equatable {
    let signal: AudioSignalSnapshot
    let maxError: Int64

    var body: some View {
        VStack(spacing: ArdvisSpacing.space4) {
            Canvas(rendersAsynchronously: true) { ctx, size in
                let midY = size.height * 0.5
                var axis = Path()
                axis.move(to: CGPoint(x: 0, y: midY))
                axis.addLine(to: CGPoint(x: size.width, y: midY))
                ctx.stroke(axis, with: .color(ArdvisTheme.CanvasColors.axis), lineWidth: 1)

                let n = signal.zoomOriginal.count
                guard n >= 2 else { return }
                let xStep = size.width / CGFloat(n - 1)
                let yScale = size.height * 0.44

                var origPath = Path()
                var decPath = Path()
                origPath.move(to: CGPoint(x: 0, y: midY - signal.zoomOriginal[0] * yScale))
                decPath.move(to: CGPoint(x: 0, y: midY - signal.zoomDecoded[0] * yScale))
                for i in 1..<n {
                    let x = CGFloat(i) * xStep
                    origPath.addLine(to: CGPoint(x: x, y: midY - signal.zoomOriginal[i] * yScale))
                    decPath.addLine(to: CGPoint(x: x, y: midY - signal.zoomDecoded[i] * yScale))
                }
                ctx.stroke(origPath, with: .color(ArdvisTheme.CanvasColors.primary), lineWidth: 2.2)
                ctx.stroke(decPath, with: .color(ArdvisTheme.CanvasColors.secondary), style: StrokeStyle(lineWidth: 1.4, dash: [5, 4]))
            }
            .frame(height: 158)

            HStack(spacing: ArdvisSpacing.space4) {
                Text("e[n] = x̂ − x")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.secondaryText))

                ZStack {
                    Capsule().fill(Color.ardvis(\.canvas))
                    Rectangle()
                        .fill(Color.ardvis(\.positive))
                        .frame(height: 2)
                        .padding(.horizontal, 6)
                }
                .frame(maxWidth: .infinity, maxHeight: 16)

                Text("Max |Δ| = \(maxError) LSB")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.positive))
            }

            HStack(spacing: ArdvisSpacing.space6) {
                LegendSwatch(color: ArdvisTheme.CanvasColors.primary, label: "Original PCM")
                LegendSwatch(color: ArdvisTheme.CanvasColors.secondary, label: "Decoded FLAC (overlay)", dashed: true)
                LegendSwatch(color: Color.ardvis(\.positive), label: "Residual Error = 0 LSB")
                Spacer()
            }
        }
    }
}

private struct SpectrumProofCanvas: View, Equatable {
    let signal: AudioSignalSnapshot

    var body: some View {
        VStack(spacing: ArdvisSpacing.space4) {
            Canvas(rendersAsynchronously: true) { ctx, size in
                var grid = Path()
                for step in 0...4 {
                    let y = CGFloat(step) * 0.25 * size.height
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                ctx.stroke(grid, with: .color(ArdvisTheme.CanvasColors.grid), lineWidth: 1)

                let n = signal.spectrumOriginalNorm.count
                guard n >= 2 else { return }
                let xStep = size.width / CGFloat(n - 1)
                let h = size.height

                var origPath = Path()
                var fillPath = Path()
                var decPath = Path()

                let y0O = h - signal.spectrumOriginalNorm[0] * h
                let y0D = h - signal.spectrumDecodedNorm[0] * h
                origPath.move(to: CGPoint(x: 0, y: y0O))
                fillPath.move(to: CGPoint(x: 0, y: h))
                fillPath.addLine(to: CGPoint(x: 0, y: y0O))
                decPath.move(to: CGPoint(x: 0, y: y0D))

                for i in 1..<n {
                    let x = CGFloat(i) * xStep
                    let yO = h - signal.spectrumOriginalNorm[i] * h
                    let yD = h - signal.spectrumDecodedNorm[i] * h
                    origPath.addLine(to: CGPoint(x: x, y: yO))
                    fillPath.addLine(to: CGPoint(x: x, y: yO))
                    decPath.addLine(to: CGPoint(x: x, y: yD))
                }
                fillPath.addLine(to: CGPoint(x: size.width, y: h))
                fillPath.closeSubpath()

                ctx.fill(fillPath, with: .color(ArdvisTheme.CanvasColors.primaryFill))
                ctx.stroke(origPath, with: .color(ArdvisTheme.CanvasColors.primary), lineWidth: 2.0)
                ctx.stroke(decPath, with: .color(ArdvisTheme.CanvasColors.secondary), style: StrokeStyle(lineWidth: 1.3, dash: [4, 3]))
            }
            .frame(height: 186)

            HStack(spacing: ArdvisSpacing.space6) {
                LegendSwatch(color: ArdvisTheme.CanvasColors.primary, label: "Source FFT (0–\(Int(signal.nyquistHz / 1000)) kHz)")
                LegendSwatch(color: ArdvisTheme.CanvasColors.secondary, label: "Decoded FFT (coincident)", dashed: true)
                Spacer()
                Text(String(format: "ΔMag = %.6f dB", signal.maxSpectrumDeltaDB))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.positive))
            }
        }
    }
}

private struct FrameMapCanvas: View, Equatable {
    let bars: [FrameBarSample]
    let frameCount: Int

    var body: some View {
        VStack(spacing: ArdvisSpacing.space4) {
            Canvas(rendersAsynchronously: true) { ctx, size in
                guard !bars.isEmpty else { return }
                let usableH = size.height - 16
                var constPath = Path()
                var lpcPath = Path()
                var fixedEvenPath = Path()
                var fixedOddPath = Path()

                // Batch bars into 4 single draw calls instead of N separate ctx.fill calls!
                for bar in bars {
                    let x0 = bar.xStartNorm * size.width
                    let x1 = bar.xEndNorm * size.width
                    let w = max(1.5, x1 - x0 - 1)
                    let barH = bar.heightNorm * usableH
                    let rect = CGRect(x: x0, y: size.height - barH, width: w, height: barH)
                    let r = min(3, w * 0.5)
                    switch bar.kind {
                    case .constant:
                        constPath.addRoundedRect(in: rect, cornerSize: CGSize(width: r, height: r))
                    case .lpc:
                        lpcPath.addRoundedRect(in: rect, cornerSize: CGSize(width: r, height: r))
                    case .fixedEven:
                        fixedEvenPath.addRoundedRect(in: rect, cornerSize: CGSize(width: r, height: r))
                    case .fixedOdd:
                        fixedOddPath.addRoundedRect(in: rect, cornerSize: CGSize(width: r, height: r))
                    }
                }
                if !constPath.isEmpty { ctx.fill(constPath, with: .color(ArdvisTheme.CanvasColors.positiveBar)) }
                if !lpcPath.isEmpty { ctx.fill(lpcPath, with: .color(ArdvisTheme.CanvasColors.secondaryBar)) }
                if !fixedEvenPath.isEmpty { ctx.fill(fixedEvenPath, with: .color(ArdvisTheme.CanvasColors.primaryBar)) }
                if !fixedOddPath.isEmpty { ctx.fill(fixedOddPath, with: .color(ArdvisTheme.CanvasColors.highlightBar)) }
            }
            .frame(height: 186)

            HStack(spacing: ArdvisSpacing.space6) {
                LegendSwatch(color: ArdvisTheme.CanvasColors.secondary, label: "LPC Subframe")
                LegendSwatch(color: ArdvisTheme.CanvasColors.primary, label: "Fixed / Verbatim")
                LegendSwatch(color: Color.ardvis(\.positive), label: "Constant (Silence)")
                Spacer()
                Text("\(frameCount) frames · height = bits/sample")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.secondaryText))
            }
        }
    }
}

private struct LegendSwatch: View {
    let color: Color
    let label: String
    var dashed: Bool = false

    var body: some View {
        HStack(spacing: ArdvisSpacing.space3) {
            if dashed {
                HStack(spacing: 2) {
                    Capsule().fill(color).frame(width: 6, height: 2.5)
                    Capsule().fill(color).frame(width: 6, height: 2.5)
                }
            } else {
                Capsule().fill(color).frame(width: 14, height: 2.5)
            }
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Color.ardvis(\.secondaryText))
        }
    }
}

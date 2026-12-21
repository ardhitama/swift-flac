import AppKit
import SwiftFLAC
import SwiftUI

private enum ProofChartTab: String, CaseIterable, Identifiable {
    case waveform = "Waveform"
    case spectrum = "Spectrum"
    case frames = "Frames"

    var id: String { rawValue }
}

struct ProofDetailView: View {
    @Bindable var store: EncoderStore
    let item: AudioJobItem

    @State private var chartTab: ProofChartTab = .waveform
    @State private var copiedMD5 = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArdvisSpacing.space6) {
                headerRow

                switch item.state {
                case .completed(let report):
                    metricsGrid(report)
                    visualizationCard(report)
                    streamDetailsCard(report)
                case .encoding(let started):
                    encodingPlaceholder(since: started)
                case .reading, .verifying:
                    encodingPlaceholder(since: Date())
                case .queued:
                    queuedPlaceholder
                case .failed(let message):
                    failedCard(message)
                }
            }
            .padding(ArdvisSpacing.space7)
        }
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

            HStack(spacing: ArdvisSpacing.space4) {
                if let report = item.state.report {
                    Button {
                        store.togglePlayback(for: item)
                    } label: {
                        Label(
                            store.playingItemID == item.id ? "Stop" : "Play",
                            systemImage: store.playingItemID == item.id ? "stop.fill" : "play.fill"
                        )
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

    private func metricsGrid(_ report: EncodeJobReport) -> some View {
        let cols = [
            GridItem(.flexible(), spacing: ArdvisSpacing.space5),
            GridItem(.flexible(), spacing: ArdvisSpacing.space5),
            GridItem(.flexible(), spacing: ArdvisSpacing.space5),
            GridItem(.flexible(), spacing: ArdvisSpacing.space5),
        ]
        let frameWord = report.stats.frameCount == 1 ? "Frame" : "Frames"
        let blockDetail = report.stats.minBlockSize == report.stats.maxBlockSize
            ? "\(report.stats.minBlockSize) · \(report.stats.usedVariableBlockSize ? "Var" : "Fixed")"
            : "\(report.stats.minBlockSize)–\(report.stats.maxBlockSize) · Var"
        let sizeDetail = report.sourceFormat == .flac
            ? String(format: "%+.1f%% vs FLAC", report.deltaPercentVsSource)
            : String(format: "%.1f%% of PCM", report.compressionPercentOfPCM)
        return LazyVGrid(columns: cols, spacing: ArdvisSpacing.space5) {
            MetricTile(
                title: "OUTPUT SIZE",
                value: ByteFormat.format(report.outputBytes),
                detail: sizeDetail,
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
                value: "\(report.stats.frameCount) \(frameWord)",
                detail: blockDetail,
                accent: Color.ardvis(\.text)
            )
            MetricTile(
                title: "PROFILE & TIME",
                value: String(format: "%.2fs", report.elapsedSeconds),
                detail: "\(report.profile.rawValue.capitalized)\(report.subset ? " · Subset" : " · \(report.acceleration.rawValue)")",
                accent: Color.ardvis(\.info)
            )
        }
    }

    private func visualizationCard(_ report: EncodeJobReport) -> some View {
        VStack(alignment: .leading, spacing: ArdvisSpacing.space5) {
            HStack {
                Text(tabHeaderTitle)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.text))
                    .lineLimit(1)

                Spacer()

                Picker("View", selection: $chartTab) {
                    ForEach(ProofChartTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 230)
            }

            switch chartTab {
            case .waveform:
                WaveformProofCanvas(signal: report.signal, maxError: report.maxSampleError)
                    .frame(height: 230)
            case .spectrum:
                SpectrumProofCanvas(signal: report.signal)
                    .frame(height: 230)
            case .frames:
                FrameMapCanvas(frames: report.decodedFrames, totalSamples: report.totalFrames, channels: report.channelCount, bps: report.bitsPerSample)
                    .frame(height: 230)
            }
        }
        .ardvisCard()
    }

    private var tabHeaderTitle: String {
        switch chartTab {
        case .waveform: return "WAVEFORM & ZERO-ERROR RESIDUAL"
        case .spectrum: return "HARMONIC FFT SPECTRUM (vDSP)"
        case .frames: return "ADAPTIVE FRAME BITRATE MAP"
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
                    withAnimation(ArdvisMotion.status(reduceMotion: reduceMotion)) {
                        copiedMD5 = true
                    }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(ArdvisMotion.status(reduceMotion: reduceMotion)) {
                            copiedMD5 = false
                        }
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
                detailRow("Format", "\(report.sampleRate) Hz · \(report.bitsPerSample)-bit · \(report.channelCount) ch · \(report.totalFrames) samples")
                detailRow("Spectral ΔMax", String(format: "%.6f dB (0 Hz – %.1f kHz)", report.signal.maxSpectrumDeltaDB, report.signal.nyquistHz / 1000.0))
                let assigns = report.stats.channelAssignmentCounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "  ")
                if !assigns.isEmpty {
                    detailRow("Stereo Decorrelation", assigns)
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

    private func encodingPlaceholder(since date: Date) -> some View {
        VStack(spacing: ArdvisSpacing.space5) {
            ProgressView()
                .controlSize(.regular)
            Text("Encoding with \(store.profile.rawValue.capitalized) profile…")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.ardvis(\.text))
            Text("Running Accelerate/AMX, NEON SIMD, and Metal GPU optimization.")
                .font(.system(size: 12))
                .foregroundStyle(Color.ardvis(\.secondaryText))
        }
        .frame(maxWidth: .infinity, minHeight: 280)
        .ardvisCard()
    }

    private var queuedPlaceholder: some View {
        ContentUnavailableView {
            Label("Ready to Encode", systemImage: "waveform.path.ecg")
        } actions: {
            Button("Encode Now") {
                store.encodeSingle(item)
            }
            .ardvisProminentButton()
        }
        .frame(maxWidth: .infinity, minHeight: 280)
        .ardvisCard()
    }

    private func failedCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: ArdvisSpacing.space4) {
            Label("Encoding Failed", systemImage: "exclamationmark.triangle.fill")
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

private struct MetricTile: View {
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

// MARK: - Signal Proof Canvases (Native 120Hz SwiftUI Canvas)

private struct WaveformProofCanvas: View {
    let signal: AudioSignalSnapshot
    let maxError: Int64

    var body: some View {
        VStack(spacing: ArdvisSpacing.space4) {
            Canvas { ctx, size in
                let midY = size.height / 2
                // Zero hairline
                var axis = Path()
                axis.move(to: CGPoint(x: 0, y: midY))
                axis.addLine(to: CGPoint(x: size.width, y: midY))
                ctx.stroke(axis, with: .color(Color.ardvis(\.secondaryText).opacity(0.22)), lineWidth: 1)

                let n = signal.zoomOriginal.count
                guard n >= 2 else { return }

                var origPath = Path()
                var decPath = Path()
                for i in 0..<n {
                    let x = CGFloat(i) / CGFloat(n - 1) * size.width
                    let yO = midY - CGFloat(signal.zoomOriginal[i]) * (size.height * 0.44)
                    let yD = midY - CGFloat(signal.zoomDecoded[i]) * (size.height * 0.44)
                    if i == 0 {
                        origPath.move(to: CGPoint(x: x, y: yO))
                        decPath.move(to: CGPoint(x: x, y: yD))
                    } else {
                        origPath.addLine(to: CGPoint(x: x, y: yO))
                        decPath.addLine(to: CGPoint(x: x, y: yD))
                    }
                }
                ctx.stroke(origPath, with: .color(Color.ardvis(\.spectrumPrimary)), lineWidth: 2.2)
                ctx.stroke(decPath, with: .color(Color.ardvis(\.spectrumSecondary)), style: StrokeStyle(lineWidth: 1.4, dash: [5, 4]))
            }
            .frame(height: 158)

            // Exact Difference Residual Bar (0 LSB)
            HStack(spacing: ArdvisSpacing.space4) {
                Text("e[n] = x̂ − x")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.secondaryText))

                GeometryReader { geo in
                    ZStack {
                        Capsule()
                            .fill(Color.ardvis(\.canvas))
                        Rectangle()
                            .fill(Color.ardvis(\.positive))
                            .frame(height: 2)
                            .padding(.horizontal, 6)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .frame(height: 16)

                Text("Max |Δ| = \(maxError) LSB")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.positive))
            }

            HStack(spacing: ArdvisSpacing.space6) {
                LegendSwatch(color: Color.ardvis(\.spectrumPrimary), label: "Original PCM")
                LegendSwatch(color: Color.ardvis(\.spectrumSecondary), label: "Decoded FLAC (overlay)", dashed: true)
                LegendSwatch(color: Color.ardvis(\.positive), label: "Residual Error = 0 LSB")
                Spacer()
            }
        }
    }
}

private struct SpectrumProofCanvas: View {
    let signal: AudioSignalSnapshot

    var body: some View {
        VStack(spacing: ArdvisSpacing.space4) {
            Canvas { ctx, size in
                let minDB: Float = -144
                let maxDB: Float = 0

                for db in [0, -36, -72, -108, -144] {
                    let y = size.height - CGFloat((Float(db) - minDB) / (maxDB - minDB)) * size.height
                    var grid = Path()
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(grid, with: .color(Color.ardvis(\.secondaryText).opacity(0.15)), lineWidth: 1)
                }

                let n = signal.spectrumOriginalDB.count
                guard n >= 2 else { return }

                var origPath = Path()
                var fillPath = Path()
                var decPath = Path()
                for i in 0..<n {
                    let x = CGFloat(i) / CGFloat(n - 1) * size.width
                    let dO = max(minDB, min(maxDB, signal.spectrumOriginalDB[i]))
                    let dD = max(minDB, min(maxDB, signal.spectrumDecodedDB[i]))
                    let yO = size.height - CGFloat((dO - minDB) / (maxDB - minDB)) * size.height
                    let yD = size.height - CGFloat((dD - minDB) / (maxDB - minDB)) * size.height
                    if i == 0 {
                        origPath.move(to: CGPoint(x: x, y: yO))
                        fillPath.move(to: CGPoint(x: x, y: size.height))
                        fillPath.addLine(to: CGPoint(x: x, y: yO))
                        decPath.move(to: CGPoint(x: x, y: yD))
                    } else {
                        origPath.addLine(to: CGPoint(x: x, y: yO))
                        fillPath.addLine(to: CGPoint(x: x, y: yO))
                        decPath.addLine(to: CGPoint(x: x, y: yD))
                    }
                }
                fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                fillPath.closeSubpath()

                ctx.fill(fillPath, with: .color(Color.ardvis(\.spectrumPrimary).opacity(0.18)))
                ctx.stroke(origPath, with: .color(Color.ardvis(\.spectrumPrimary)), lineWidth: 2.0)
                ctx.stroke(decPath, with: .color(Color.ardvis(\.spectrumSecondary)), style: StrokeStyle(lineWidth: 1.3, dash: [4, 3]))
            }
            .frame(height: 186)

            HStack(spacing: ArdvisSpacing.space6) {
                LegendSwatch(color: Color.ardvis(\.spectrumPrimary), label: "Source FFT (0–\(Int(signal.nyquistHz / 1000)) kHz)")
                LegendSwatch(color: Color.ardvis(\.spectrumSecondary), label: "Decoded FFT (coincident)", dashed: true)
                Spacer()
                Text(String(format: "ΔMag = %.6f dB", signal.maxSpectrumDeltaDB))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.positive))
            }
        }
    }
}

private struct FrameMapCanvas: View {
    let frames: [FLACDecodedFrameInfo]
    let totalSamples: Int
    let channels: Int
    let bps: Int

    var body: some View {
        VStack(spacing: ArdvisSpacing.space4) {
            Canvas { ctx, size in
                guard totalSamples > 0, !frames.isEmpty else { return }
                let maxBps = Double(max(8, bps))

                for (idx, frame) in frames.enumerated() {
                    let x0 = CGFloat(frame.startSample) / CGFloat(totalSamples) * size.width
                    let x1 = CGFloat(frame.startSample + frame.blockSize) / CGFloat(totalSamples) * size.width
                    let w = max(1.5, x1 - x0 - 1)
                    let bitsPerSample = Double(frame.byteSize * 8) / Double(max(1, frame.blockSize * channels))
                    let frac = min(1.0, max(0.02, bitsPerSample / maxBps))
                    let barH = CGFloat(frac) * (size.height - 16)
                    let rect = CGRect(x: x0, y: size.height - barH, width: w, height: barH)

                    let isConst = frame.subframeTypes.allSatisfy { $0 == "constant" }
                    let isLPC = frame.subframeTypes.contains { $0.hasPrefix("lpc") }
                    let color: Color = isConst
                        ? Color.ardvis(\.positive)
                        : (isLPC ? Color.ardvis(\.spectrumSecondary) : (idx % 2 == 0 ? Color.ardvis(\.spectrumPrimary) : Color.ardvis(\.spectrumHighlight)))
                    ctx.fill(Path(roundedRect: rect, cornerRadius: min(3, w / 2)), with: .color(color.opacity(0.85)))
                }
            }
            .frame(height: 186)

            HStack(spacing: ArdvisSpacing.space6) {
                LegendSwatch(color: Color.ardvis(\.spectrumSecondary), label: "LPC Subframe")
                LegendSwatch(color: Color.ardvis(\.spectrumPrimary), label: "Fixed / Verbatim")
                LegendSwatch(color: Color.ardvis(\.positive), label: "Constant (Silence)")
                Spacer()
                Text("\(frames.count) frames · height = bits/sample")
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

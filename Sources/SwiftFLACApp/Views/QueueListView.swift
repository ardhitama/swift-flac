import AppKit
import SwiftFLAC
import SwiftUI

/// Batch conversion queue column.
/// Observation is strictly scoped: `QueueListView` observes only `store.items` (array membership),
/// `BatchProgressBannerView` observes batch counters, and each `QueueRowView` observes ONLY its own
/// `AudioJobItem` (`isSelected` + `state`), so selecting a row invalidates exactly 2 rows in O(1).
struct QueueListView: View {
    let store: EncoderStore

    var body: some View {
        VStack(spacing: 0) {
            BatchProgressBannerView(store: store)

            ScrollView {
                LazyVStack(spacing: ArdvisSpacing.space1) {
                    ForEach(store.items) { item in
                        QueueRowView(item: item, store: store)
                    }
                }
                .padding(.horizontal, ArdvisMetrics.columnMargin)
                .padding(.vertical, ArdvisSpacing.space4)
            }
        }
        .background(Color.ardvis(\.canvas))
    }
}

/// Quiet batch conversion progress strip shown only while encoding a batch.
private struct BatchProgressBannerView: View {
    let store: EncoderStore

    var body: some View {
        if store.isEncodingBatch && store.batchTotalTargetCount > 0 {
            VStack(alignment: .leading, spacing: ArdvisSpacing.space3) {
                HStack {
                    let currentIndex = min(store.batchProcessedCount + 1, store.batchTotalTargetCount)
                    let stageSuffix = store.activeStageText.isEmpty ? "" : " · \(store.activeStageText)"
                    Text("Converting \(currentIndex) of \(store.batchTotalTargetCount)\(stageSuffix)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.ardvis(\.text))
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer()
                    let pctDone = Int((store.batchProgressFraction * 100.0).rounded())
                    Text("\(pctDone)%")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.ardvis(\.secondaryText))
                        .monospacedDigit()
                }

                ProgressView(value: store.batchProgressFraction)
                    .progressViewStyle(.linear)
            }
            .padding(.horizontal, ArdvisSpacing.space5)
            .padding(.vertical, ArdvisSpacing.space4)
            .background(Color.ardvis(\.panel))

            Divider()
        }
    }
}

private struct QueueRowView: View {
    let item: AudioJobItem
    let store: EncoderStore

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let selected = item.isSelected
        HStack(spacing: ArdvisSpacing.space4) {
            statusGlyph
                .frame(width: 18)

            VStack(alignment: .leading, spacing: ArdvisSpacing.space1) {
                Text(item.fileName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.ardvis(\.text))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: ArdvisSpacing.space3) {
                    Text(item.routeBadgeText)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(item.isFlacSource ? Color.ardvis(\.warning) : Color.ardvis(\.info))

                    Text(subtitleText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.ardvis(\.secondaryText))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: ArdvisSpacing.space4)

            trailingSummary
        }
        .padding(.horizontal, ArdvisMetrics.containerInset)
        .padding(.vertical, ArdvisSpacing.space4)
        .background {
            // Animate ONLY the flat capsule fill — never wrap text glyphs in RBInterpolatedDisplayListContents.
            ArdvisRowShape()
                .fill(selected ? Color.ardvis(\.selection) : (isHovered ? Color.ardvis(\.hover) : Color.clear))
                .animation(ArdvisMotion.selection(reduceMotion: reduceMotion), value: selected)
        }
        .contentShape(ArdvisRowShape())
        .onTapGesture {
            store.select(item.id)
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Encode") {
                store.encodeSingle(item)
            }
            .disabled(item.state.isRunning)
            if let report = item.state.report {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([report.outputURL])
                }
                Button("Copy MD5") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report.streamInfo.md5Hex, forType: .string)
                }
            }
            Divider()
            Button("Remove", role: .destructive) {
                store.removeItem(item)
            }
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch item.state {
        case .queued:
            Image(systemName: "waveform")
                .font(.system(size: 13))
                .foregroundStyle(Color.ardvis(\.secondaryText))
        case .encoding:
            ProgressView()
                .controlSize(.small)
        case .completed(let report):
            Image(systemName: report.verifiedBitExact ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.system(size: 14))
                .foregroundStyle(Color.ardvis(\.positive))
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(Color.ardvis(\.destructive))
        }
    }

    private var subtitleText: String {
        switch item.state {
        case .queued:
            return ByteFormat.format(item.sourceFileBytes)
        case .encoding:
            let stage = item.progressStage.isEmpty ? "Converting" : item.progressStage
            let pct = Int((item.progress * 100.0).rounded())
            return "\(stage) · \(pct)%"
        case .completed(let r):
            return r.compactSpecsText
        case .failed(let msg):
            return msg
        }
    }

    @ViewBuilder
    private var trailingSummary: some View {
        switch item.state {
        case .encoding:
            Text("\(Int((item.progress * 100.0).rounded()))%")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.ardvis(\.info))
                .monospacedDigit()
        case .completed(let report):
            VStack(alignment: .trailing, spacing: ArdvisSpacing.space1) {
                Text(report.deltaPercentText)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(report.deltaPercentVsSource <= 0 ? Color.ardvis(\.positive) : Color.ardvis(\.warning))
                    .monospacedDigit()

                Text(report.sizeTransitionText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.secondaryText))
                    .monospacedDigit()
            }
        case .queued:
            Button("Encode") {
                store.encodeSingle(item)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.ardvis(\.accent))
        default:
            EmptyView()
        }
    }
}

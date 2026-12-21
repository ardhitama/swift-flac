import AppKit
import SwiftFLAC
import SwiftUI

struct QueueListView: View {
    @Bindable var store: EncoderStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            LazyVStack(spacing: ArdvisSpacing.space1) {
                ForEach(store.items) { item in
                    QueueRowView(
                        item: item,
                        isSelected: store.selectedItemID == item.id,
                        onSelect: {
                            withAnimation(ArdvisMotion.selection(reduceMotion: reduceMotion)) {
                                store.selectedItemID = item.id
                            }
                        },
                        onEncode: { store.encodeSingle(item) },
                        onRemove: { store.removeItem(item) }
                    )
                }
            }
            .padding(.horizontal, ArdvisMetrics.columnMargin)
            .padding(.vertical, ArdvisSpacing.space4)
        }
        .background(Color.ardvis(\.canvas))
    }
}

private struct QueueRowView: View {
    let item: AudioJobItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onEncode: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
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
                    Text(item.isFlacSource ? "FLAC→FLAC" : "\(item.sourceFormatLabel)→FLAC")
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
        .ardvisSelectionSurface(isSelected: isSelected, isHovered: isHovered)
        .contentShape(ArdvisRowShape())
        .onTapGesture(perform: onSelect)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Encode", action: onEncode)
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
            Button("Remove", role: .destructive, action: onRemove)
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch item.state {
        case .queued:
            Image(systemName: "waveform")
                .font(.system(size: 13))
                .foregroundStyle(Color.ardvis(\.secondaryText))
        case .reading, .encoding, .verifying:
            ProgressView()
                .controlSize(.small)
        case .completed(let report):
            Image(systemName: report.verifiedBitExact ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.system(size: 14))
                .foregroundStyle(Color.ardvis(\.positive))
                .contentTransition(.symbolEffect(.replace))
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
        case .reading:
            return "Reading audio…"
        case .encoding:
            return "Encoding…"
        case .verifying:
            return "Verifying bit-exact PCM…"
        case .completed(let r):
            let khz = (r.sampleRate % 1000 == 0) ? "\(r.sampleRate / 1000)k" : String(format: "%.1fk", Double(r.sampleRate) / 1000.0)
            return "\(khz) · \(r.bitsPerSample)b · \(r.channelCount)ch"
        case .failed(let msg):
            return msg
        }
    }

    @ViewBuilder
    private var trailingSummary: some View {
        switch item.state {
        case .completed(let report):
            VStack(alignment: .trailing, spacing: ArdvisSpacing.space1) {
                let pct = report.deltaPercentVsSource
                Text(String(format: "%+.1f%%", pct))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(pct <= 0 ? Color.ardvis(\.positive) : Color.ardvis(\.warning))
                    .contentTransition(ArdvisMotion.numericText(value: pct, reduceMotion: reduceMotion))

                Text("\(ByteFormat.format(report.sourceFileBytes)) → \(ByteFormat.format(report.outputBytes))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.ardvis(\.secondaryText))
            }
        case .queued:
            Button("Encode", action: onEncode)
                .buttonStyle(.borderless)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.ardvis(\.accent))
        default:
            EmptyView()
        }
    }
}

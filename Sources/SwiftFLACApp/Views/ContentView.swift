import AppKit
import SwiftFLAC
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class UIWorkspaceState {
    var showInspector: Bool = true
}

/// Root batch converter shell.
/// Observes ONLY `store.hasItems`, `workspace.showInspector`, and `store.statusMessage != nil`.
/// All high-frequency queue, selection, batch-counter, and chart-tab updates are isolated
/// inside leaf subviews so mutations never re-evaluate the split view or toolbar tree.
struct ContentView: View {
    let store: EncoderStore
    @Bindable var workspace: UIWorkspaceState
    let chartState: ChartSelectionState
    @State private var isDropTargeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if !store.hasItems {
                emptyState
            } else {
                HSplitView {
                    QueueListView(store: store)
                        .frame(minWidth: 280, idealWidth: 320, maxWidth: 400)

                    DetailPaneContainer(store: store, chartState: chartState)
                        .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 1020, minHeight: 640)
        .background(Color.ardvis(\.canvas))
        .overlay {
            if isDropTargeted {
                ArdvisDropHighlight(cornerRadius: ArdvisMetrics.concentricCornerRadius())
                    .padding(ArdvisSpacing.space4)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .inspector(isPresented: $workspace.showInspector) {
            SettingsInspectorView(store: store)
                .inspectorColumnWidth(min: 245, ideal: 268, max: 320)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    openAudioFiles()
                } label: {
                    Label("Add Files", systemImage: "plus")
                }
                .help("Add WAV, FLAC, AIFF, CAF, or ALAC files and folders")

                Menu {
                    Button("Harmonic Proof Wave (24-bit WAV)") {
                        store.generateAndQueueHarmonicWave(autoEncode: true)
                    }
                    Button("Chirp Sweep (FLAC → FLAC)") {
                        store.generateAndQueueSampleFlacToFlac(autoEncode: true)
                    }
                    Divider()
                    Button("Clear Completed") {
                        store.clearCompleted()
                    }
                    Button("Clear Queue", role: .destructive) {
                        store.clearAll()
                    }
                } label: {
                    Label("Batch", systemImage: "waveform.badge.plus")
                }
                .help("Generate proof waves or clear the batch queue")
            }

            ToolbarItem(placement: .principal) {
                BatchToolbarSummaryView(store: store)
            }

            ToolbarItemGroup(placement: .primaryAction) {
                BatchToolbarPrimaryAction(store: store)

                Button {
                    withAnimation(ArdvisMotion.panel(reduceMotion: reduceMotion)) {
                        workspace.showInspector.toggle()
                    }
                } label: {
                    Label("Inspector", systemImage: "sidebar.trailing")
                }
                .help("Show or hide encoding settings")
            }
        }
        .alert(
            "Playback Notice",
            isPresented: Binding(
                get: { store.statusMessage != nil },
                set: { if !$0 { store.statusMessage = nil } }
            )
        ) {
            Button("Done", role: .cancel) { store.statusMessage = nil }
        } message: {
            Text(store.statusMessage ?? "")
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Drop Audio Files or Folders", systemImage: "waveform")
        } actions: {
            HStack(spacing: ArdvisSpacing.space4) {
                Button("Add Audio Files…") {
                    openAudioFiles()
                }
                .ardvisProminentButton()

                Button("Try Harmonic Proof") {
                    store.generateAndQueueHarmonicWave(autoEncode: true)
                    store.generateAndQueueSampleFlacToFlac(autoEncode: true)
                }
                .ardvisContentButton()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.ardvis(\.canvas))
    }

    private func openAudioFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.wav, .aiff, .audio]
        if let flac = UTType(filenameExtension: "flac") {
            types.append(flac)
        }
        panel.allowedContentTypes = types
        if panel.runModal() == .OK {
            store.addFiles(panel.urls, autoEncode: false)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                if let url {
                    Task { @MainActor in
                        store.addFiles([url], autoEncode: false)
                    }
                }
            }
        }
        return accepted
    }
}

/// Scoped detail pane observer — only invalidates when `store.selectedItem` changes.
private struct DetailPaneContainer: View {
    let store: EncoderStore
    let chartState: ChartSelectionState

    var body: some View {
        if let selected = store.selectedItem {
            ProofDetailView(store: store, item: selected, chartState: chartState)
        } else {
            ContentUnavailableView("Select an Audio File", systemImage: "waveform")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.ardvis(\.canvas))
        }
    }
}

/// Scoped toolbar summary — observes O(1) cached counters only.
private struct BatchToolbarSummaryView: View {
    let store: EncoderStore

    var body: some View {
        if store.totalCompletedCount > 0 {
            let savedPct = store.totalSourceBytesCompleted > 0
                ? (Double(store.totalOutputBytesCompleted - store.totalSourceBytesCompleted) / Double(store.totalSourceBytesCompleted)) * 100.0
                : 0.0
            HStack(spacing: ArdvisSpacing.space3) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.ardvis(\.positive))
                Text("\(store.totalCompletedCount) Verified")
                    .foregroundStyle(Color.ardvis(\.text))
                    .monospacedDigit()
                Text(String(format: "%+.1f%%", savedPct))
                    .foregroundStyle(Color.ardvis(\.positive))
                    .monospacedDigit()
            }
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .padding(.horizontal, ArdvisSpacing.space4)
        }
    }
}

/// Scoped toolbar primary batch button — observes ONLY `isEncodingBatch` and `hasItems`.
private struct BatchToolbarPrimaryAction: View {
    let store: EncoderStore

    var body: some View {
        if store.isEncodingBatch {
            Button {
                store.cancelEncoding()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .ardvisContentButton()
        } else if store.hasItems {
            Button {
                store.encodeAll()
            } label: {
                Label("Convert All", systemImage: "play.fill")
            }
            .ardvisProminentButton()
        }
    }
}

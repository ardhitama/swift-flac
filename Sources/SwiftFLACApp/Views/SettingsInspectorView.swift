import AppKit
import SwiftFLAC
import SwiftUI

struct SettingsInspectorView: View {
    @Bindable var store: EncoderStore
    @State private var showAdvanced = false

    var body: some View {
        Form {
            Section("Compression") {
                Picker("Profile", selection: $store.profile) {
                    Text("Fast").tag(CompressionProfile.fast)
                    Text("Balanced").tag(CompressionProfile.balanced)
                    Text("Max").tag(CompressionProfile.max)
                    Text("Ultra").tag(CompressionProfile.ultra)
                }
                .help("Ultra is the default highest compression mode using full variable-blocksize DP, Rice-Fisher lattice quantization, and ML optimization.")

                Toggle("Streamable subset", isOn: $store.subset)
                    .help("Enforces RFC 9639 streamable subset bounds (192–4608 samples <= 48 kHz, LPC order <= 12) for Core Audio and hardware decoders.")

                Toggle("Verify lossless round-trip", isOn: $store.verifyLossless)
                    .help("Decodes every encoded FLAC with SwiftFLAC's pure-Swift decoder to verify CRC-8, CRC-16, MD5, and 0 LSB sample error.")

                Toggle("Keep FLAC metadata", isOn: $store.preserveMetadata)
                    .help("Preserves Vorbis comments, artwork, and cuesheets when re-encoding FLAC -> FLAC.")
            }

            Section("Engine") {
                Picker("Acceleration", selection: $store.acceleration) {
                    Text("Auto").tag(AccelerationMode.auto)
                    Text("Metal GPU").tag(AccelerationMode.metal)
                    Text("Accelerate").tag(AccelerationMode.accelerate)
                    Text("CPU").tag(AccelerationMode.cpu)
                }

                Picker("ML optimization", selection: $store.mlMode) {
                    Text("Auto").tag(MLOptimizationMode.auto)
                    Text("Optimize").tag(MLOptimizationMode.optimize)
                    Text("Off").tag(MLOptimizationMode.off)
                }
                .help("Cholesky-whitened differentiable Rice-entropy optimization and spectral change-point anchors.")

                LabeledContent("Hardware") {
                    Text(shortHardwareSummary)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color.ardvis(\.secondaryText))
                        .lineLimit(1)
                }
                .help(HardwareCapabilities.current.description)
            }

            Section("Output") {
                Picker("Destination", selection: $store.outputMode) {
                    ForEach(OutputDestinationMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }

                if store.outputMode == .customFolder {
                    HStack {
                        Text(store.customOutputDirectory?.lastPathComponent ?? "None")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.ardvis(\.secondaryText))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Choose…") {
                            chooseOutputFolder()
                        }
                        .ardvisContentButton()
                    }
                }
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    Toggle("Variable block size", isOn: $store.useVariableBlockSize)

                    Stepper("Max LPC order: \(effectiveLPC)", value: $store.maxLPCOrder, in: 0...32)
                        .disabled(store.subset)

                    Stepper("Max partition order: \(effectivePart)", value: $store.maxPartitionOrder, in: 0...15)
                        .disabled(store.subset)
                }
            }
        }
        .ardvisForm()
    }

    private var shortHardwareSummary: String {
        let caps = HardwareCapabilities.current
        var tags: [String] = []
        if caps.hasMetal { tags.append("Metal") }
        if caps.hasAccelerate { tags.append("AMX") }
        tags.append("NEON")
        if caps.hasCoreML { tags.append("ANE") }
        return tags.joined(separator: " · ")
    }

    private var effectiveLPC: Int {
        store.subset ? min(store.maxLPCOrder, 12) : store.maxLPCOrder
    }

    private var effectivePart: Int {
        store.subset ? min(store.maxPartitionOrder, 8) : store.maxPartitionOrder
    }

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            store.customOutputDirectory = panel.url
        }
    }
}

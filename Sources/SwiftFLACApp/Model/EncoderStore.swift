import Accelerate
import AVFoundation
import Foundation
import SwiftFLAC
import SwiftUI

public enum OutputDestinationMode: String, CaseIterable, Identifiable, Sendable {
    case sameFolder = "Same Folder"
    case customFolder = "Custom Folder"

    public var id: String { rawValue }
}

/// Pre-computed normalized frame bar ready for zero-allocation Canvas drawing.
public struct FrameBarSample: Sendable, Equatable {
    public enum Kind: UInt8, Sendable, Equatable {
        case constant = 0
        case lpc = 1
        case fixedEven = 2
        case fixedOdd = 3
    }

    public let xStartNorm: CGFloat
    public let xEndNorm: CGFloat
    public let heightNorm: CGFloat
    public let kind: Kind
}

public struct AudioSignalSnapshot: Sendable, Equatable {
    public let zoomOriginal: [CGFloat]
    public let zoomDecoded: [CGFloat]
    public let spectrumOriginalNorm: [CGFloat]
    public let spectrumDecodedNorm: [CGFloat]
    public let frameBars: [FrameBarSample]
    public let maxSpectrumDeltaDB: Double
    public let nyquistHz: Double
}

public struct EncodeJobReport: Sendable {
    public let outputURL: URL
    public let sourceFormat: AudioInputFormat
    public let sourceFileBytes: Int
    public let pcmBytes: Int
    public let outputBytes: Int
    public let sampleRate: Int
    public let bitsPerSample: Int
    public let channelCount: Int
    public let totalFrames: Int
    public let elapsedSeconds: Double
    public let stats: EncodeStats
    public let streamInfo: FLACStreamInfo
    public let decodedFrameCount: Int
    public let verifiedBitExact: Bool
    public let maxSampleError: Int64
    public let md5Verified: Bool
    public let profile: CompressionProfile
    public let subset: Bool
    public let acceleration: AccelerationMode
    public let mlMode: MLOptimizationMode
    public let signal: AudioSignalSnapshot

    // Pre-formatted strings computed once off MainActor so SwiftUI bodies do zero formatting work.
    public let compactSpecsText: String
    public let outputSizeText: String
    public let sizeTransitionText: String
    public let deltaPercentText: String
    public let sizeDetailText: String
    public let framingValueText: String
    public let framingDetailText: String
    public let elapsedText: String
    public let profileDetailText: String
    public let formatFullText: String
    public let spectralDeltaText: String
    public let stereoSummaryText: String

    public var deltaPercentVsSource: Double {
        sourceFileBytes > 0 ? (Double(outputBytes - sourceFileBytes) / Double(sourceFileBytes)) * 100.0 : 0
    }
}

public enum EncodeJobState: Sendable {
    case queued
    case encoding(startedAt: Date)
    case completed(EncodeJobReport)
    case failed(String)

    public var isRunning: Bool {
        if case .encoding = self { return true }
        return false
    }

    public var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    public var report: EncodeJobReport? {
        if case .completed(let r) = self { return r }
        return nil
    }
}

private struct DiscoveredAudioFile: Sendable {
    let url: URL
    let fileBytes: Int
}

private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

@MainActor
@Observable
public final class AudioJobItem: Identifiable {
    public let id = UUID()
    public let sourceURL: URL
    public let fileName: String
    public let sourceExtension: String
    public let isFlacSource: Bool
    public var sourceFormatLabel: String
    public var sourceFileBytes: Int
    public var state: EncodeJobState = .queued
    public var progress: Double = 0
    public var progressStage: String = ""
    /// Updated in O(1) for only the 2 affected rows on selection change, avoiding O(N) list invalidation.
    public var isSelected: Bool = false

    public var routeBadgeText: String {
        isFlacSource ? "FLAC→FLAC" : "\(sourceFormatLabel)→FLAC"
    }

    public init(url: URL, fileBytes: Int) {
        self.sourceURL = url
        self.fileName = url.lastPathComponent
        self.sourceExtension = url.pathExtension.lowercased()
        self.isFlacSource = self.sourceExtension == "flac"
        self.sourceFormatLabel = url.pathExtension.isEmpty ? "AUDIO" : url.pathExtension.uppercased()
        self.sourceFileBytes = fileBytes
    }
}

@MainActor
@Observable
public final class EncoderStore {
    // Queue & O(1) Selection
    public var items: [AudioJobItem] = []
    public private(set) var selectedItemID: UUID? = nil
    public private(set) var selectedItem: AudioJobItem? = nil
    public private(set) var hasItems: Bool = false

    // O(1) Incremental Batch Telemetry (eliminates O(N) array scans in SwiftUI bodies)
    public private(set) var totalCompletedCount: Int = 0
    public private(set) var totalFailedCount: Int = 0
    public private(set) var totalSourceBytesCompleted: Int = 0
    public private(set) var totalOutputBytesCompleted: Int = 0
    public private(set) var batchTotalTargetCount: Int = 0
    public private(set) var batchProcessedCount: Int = 0
    public private(set) var activeItemProgress: Double = 0
    public private(set) var activeStageText: String = ""

    // Encoder Configuration — defaults to MAXIMUM COMPRESSION (.ultra)
    public var profile: CompressionProfile = .ultra
    public var subset: Bool = false
    public var acceleration: AccelerationMode = .auto
    public var mlMode: MLOptimizationMode = .auto
    public var preserveMetadata: Bool = true
    public var verifyLossless: Bool = true
    public var useVariableBlockSize: Bool = true
    public var maxLPCOrder: Int = 32
    public var maxPartitionOrder: Int = 15

    // Output Destination
    public var outputMode: OutputDestinationMode = .sameFolder
    public var customOutputDirectory: URL? = nil

    // Playback & Run State
    public var isEncodingBatch: Bool = false
    public var playingItemID: UUID? = nil
    public var statusMessage: String? = nil

    private var batchTask: Task<Void, Never>? = nil
    private var activeCancelFlag: AtomicCancelFlag? = nil
    private var audioPlayer: AVAudioPlayer? = nil
    private var knownPaths: Set<String> = []

    public init() {}

    public var batchProgressFraction: Double {
        guard batchTotalTargetCount > 0 else { return 0 }
        let combined = Double(batchProcessedCount) + (isEncodingBatch ? activeItemProgress : 0.0)
        return min(1.0, combined / Double(batchTotalTargetCount))
    }

    public var activeConfigSnapshot: EncoderConfig {
        EncoderConfig(
            profile: profile,
            subset: subset,
            maxLPCOrder: subset ? min(maxLPCOrder, 12) : maxLPCOrder,
            maxPartitionOrder: subset ? min(maxPartitionOrder, 8) : maxPartitionOrder,
            allowEscapeCoding: true,
            useVariableBlockSize: useVariableBlockSize,
            fixedBlockSize: nil,
            acceleration: acceleration,
            mlMode: mlMode
        )
    }

    public func select(_ id: UUID?) {
        guard selectedItemID != id else { return }
        selectedItem?.isSelected = false
        selectedItemID = id
        if let id, let target = items.first(where: { $0.id == id }) {
            target.isSelected = true
            selectedItem = target
        } else {
            selectedItem = nil
        }
    }

    public func addFiles(_ urls: [URL], autoEncode: Bool = false) {
        Task { @MainActor in
            await addFilesAsync(urls, autoEncode: autoEncode)
        }
    }

    /// Discovers files & stats sizes off the MainActor, then inserts them in a single batched UI mutation.
    public func addFilesAsync(_ urls: [URL], autoEncode: Bool = false) async {
        let discovered = await Task.detached(priority: .userInitiated) {
            Self.discoverAudioFiles(from: urls)
        }.value

        var newlyAdded: [AudioJobItem] = []
        newlyAdded.reserveCapacity(discovered.count)
        for entry in discovered {
            let key = entry.url.standardizedFileURL.path
            if knownPaths.insert(key).inserted {
                newlyAdded.append(AudioJobItem(url: entry.url, fileBytes: entry.fileBytes))
            }
        }
        guard !newlyAdded.isEmpty else { return }

        items.append(contentsOf: newlyAdded)
        if !hasItems { hasItems = true }
        if selectedItemID == nil, let first = items.first {
            select(first.id)
        }

        if autoEncode && !isEncodingBatch {
            encodePending()
        }
    }

    public func sortItemsBySizeAscending() {
        items.sort { $0.sourceFileBytes < $1.sourceFileBytes }
        if let first = items.first {
            select(first.id)
        }
    }

    public func removeItem(_ item: AudioJobItem) {
        if playingItemID == item.id {
            stopPlayback()
        }
        knownPaths.remove(item.sourceURL.standardizedFileURL.path)
        items.removeAll { $0.id == item.id }
        hasItems = !items.isEmpty
        recomputeBatchTotals()
        if selectedItemID == item.id {
            select(items.first?.id)
        }
    }

    public func clearCompleted() {
        for item in items where item.state.isCompleted {
            knownPaths.remove(item.sourceURL.standardizedFileURL.path)
            if playingItemID == item.id { stopPlayback() }
        }
        items.removeAll { $0.state.isCompleted }
        hasItems = !items.isEmpty
        recomputeBatchTotals()
        if let sel = selectedItemID, !items.contains(where: { $0.id == sel }) {
            select(items.first?.id)
        }
    }

    public func clearAll() {
        cancelEncoding()
        stopPlayback()
        knownPaths.removeAll()
        items.removeAll()
        hasItems = false
        select(nil)
        recomputeBatchTotals()
    }

    public func cancelEncoding() {
        activeCancelFlag?.cancel()
        activeCancelFlag = nil
        batchTask?.cancel()
        batchTask = nil
        isEncodingBatch = false
        batchTotalTargetCount = 0
        batchProcessedCount = 0
        activeItemProgress = 0
        activeStageText = ""
        for item in items where item.state.isRunning {
            item.state = .queued
            item.progress = 0
            item.progressStage = ""
        }
    }

    public func encodePending() {
        guard !isEncodingBatch else { return }
        let targets = items.filter {
            switch $0.state {
            case .queued, .failed: return true
            default: return false
            }
        }
        guard !targets.isEmpty else { return }
        runQueue(targets)
    }

    public func encodeAll() {
        guard !isEncodingBatch, !items.isEmpty else { return }
        for item in items {
            item.state = .queued
        }
        recomputeBatchTotals()
        runQueue(items)
    }

    public func encodeSingle(_ item: AudioJobItem) {
        guard !item.state.isRunning else { return }
        item.state = .queued
        recomputeBatchTotals()
        runQueue([item])
    }

    private func recomputeBatchTotals() {
        var done = 0
        var failed = 0
        var srcBytes = 0
        var outBytes = 0
        for item in items {
            switch item.state {
            case .completed(let r):
                done += 1
                srcBytes += r.sourceFileBytes
                outBytes += r.outputBytes
            case .failed:
                failed += 1
            default:
                break
            }
        }
        totalCompletedCount = done
        totalFailedCount = failed
        totalSourceBytesCompleted = srcBytes
        totalOutputBytesCompleted = outBytes
    }

    private func runQueue(_ targets: [AudioJobItem]) {
        isEncodingBatch = true
        batchTotalTargetCount = targets.count
        batchProcessedCount = 0
        activeItemProgress = 0
        activeStageText = ""

        let config = activeConfigSnapshot
        let keepMeta = preserveMetadata
        let doVerify = verifyLossless
        let mode = outputMode
        let customDir = customOutputDirectory
        let cancelFlag = AtomicCancelFlag()
        activeCancelFlag = cancelFlag

        batchTask = Task {
            for item in targets {
                if Task.isCancelled || cancelFlag.isCancelled { break }
                let srcURL = item.sourceURL
                let outURL = Self.resolveOutputURL(for: srcURL, mode: mode, customDir: customDir)

                // Single state transition into .encoding (avoids redundant back-to-back SwiftUI row update).
                item.progress = 0.01
                item.progressStage = "Reading"
                activeItemProgress = 0.01
                activeStageText = "Reading"
                item.state = .encoding(startedAt: Date())
                do {
                    // Use .utility QoS so heavy multi-core FLAC/Metal compression never starves the Main Thread or WindowServer.
                    let onProgress: @Sendable (Double, String) -> Void = { [self, item] fraction, stage in
                        Task { @MainActor in
                            guard !cancelFlag.isCancelled, item.state.isRunning else { return }
                            item.progress = fraction
                            item.progressStage = stage
                            self.activeItemProgress = fraction
                            self.activeStageText = stage
                        }
                    }
                    let report = try await Task.detached(priority: .utility) {
                        try Self.performEncodeAndVerify(
                            sourceURL: srcURL,
                            outputURL: outURL,
                            config: config,
                            preserveMetadata: keepMeta,
                            verifyLossless: doVerify,
                            shouldCancel: { cancelFlag.isCancelled },
                            onProgress: onProgress
                        )
                    }.value
                    if Task.isCancelled || cancelFlag.isCancelled { break }
                    item.progress = 1.0
                    item.progressStage = ""
                    activeItemProgress = 0
                    activeStageText = ""
                    item.sourceFormatLabel = report.sourceFormat.displayName
                    item.sourceFileBytes = report.sourceFileBytes
                    item.state = .completed(report)
                    totalCompletedCount += 1
                    totalSourceBytesCompleted += report.sourceFileBytes
                    totalOutputBytesCompleted += report.outputBytes
                } catch is CancellationError {
                    item.state = .queued
                    item.progress = 0
                    item.progressStage = ""
                    break
                } catch {
                    if Task.isCancelled || cancelFlag.isCancelled {
                        item.state = .queued
                        item.progress = 0
                        item.progressStage = ""
                        break
                    }
                    item.progress = 0
                    item.progressStage = ""
                    item.state = .failed("Couldn’t encode \"\(item.fileName)\". \(error)")
                    totalFailedCount += 1
                }
                batchProcessedCount += 1
            }
            activeItemProgress = 0
            activeStageText = ""
            isEncodingBatch = false
            activeCancelFlag = nil
            batchTask = nil
        }
    }

    public func togglePlayback(for item: AudioJobItem) {
        if playingItemID == item.id {
            stopPlayback()
            return
        }
        stopPlayback()
        guard let url = item.state.report?.outputURL ?? Optional(item.sourceURL) else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.play()
            audioPlayer = player
            playingItemID = item.id
            let duration = player.duration
            let targetID = item.id
            Task {
                try? await Task.sleep(for: .seconds(duration + 0.1))
                if self.playingItemID == targetID && self.audioPlayer?.isPlaying == false {
                    self.playingItemID = nil
                }
            }
        } catch {
            statusMessage = "Couldn’t play \"\(url.lastPathComponent)\". Try enabling Streamable Subset for Core Audio playback."
        }
    }

    public func stopPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        playingItemID = nil
    }

    // MARK: - Background Proof Wave & Sample FLAC Generators (Zero Main-Thread Compute/I/O)

    public func generateAndQueueHarmonicWave(autoEncode: Bool = true) {
        Task { @MainActor in
            await generateAndQueueHarmonicWaveAsync(autoEncode: autoEncode)
        }
    }

    public func generateAndQueueHarmonicWaveAsync(autoEncode: Bool = true) async {
        let wavURL = await Task.detached(priority: .utility) { () -> URL? in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftFLACStudioSamples")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("harmonic_chord_24bit.wav")

            let sr = 48_000
            let bps = 24
            let n = 48_000
            let full = Double(1 << (bps - 1))
            var l = [Int32](repeating: 0, count: n)
            var r = [Int32](repeating: 0, count: n)
            let overtones: [(Double, Double, Double)] = [
                (1, 0.42, 0.0), (2, 0.22, 0.35), (3, 0.145, 0.9),
                (4, 0.088, 1.4), (5, 0.062, 2.1), (7, 0.036, 0.55), (9, 0.022, 1.75),
            ]
            for i in 0..<n {
                let t = Double(i) / Double(sr)
                let env = min(1.0, t / 0.03) * min(1.0, (1.0 - t) / 0.04) * (0.86 + 0.14 * sin(2 * .pi * 2.5 * t))
                var sL = 0.0, sR = 0.0
                for (m, a, ph) in overtones {
                    let ang = 2.0 * .pi * 220.0 * m * t
                    sL += a * sin(ang + ph)
                    sR += a * sin(ang + ph + 0.12)
                }
                l[i] = Int32((env * sL * full * 0.82).rounded())
                r[i] = Int32((env * sR * full * 0.82).rounded())
            }
            let audio = SwiftFLAC.AudioBuffer(sampleRate: sr, bitsPerSample: bps, channels: [l, r])
            return Self.writeSimpleWAV(audio, to: url) ? url : nil
        }.value

        if let wavURL {
            await addFilesAsync([wavURL], autoEncode: autoEncode)
            if let added = items.last { select(added.id) }
        }
    }

    public func generateAndQueueSampleFlacToFlac(autoEncode: Bool = true) {
        Task { @MainActor in
            await generateAndQueueSampleFlacToFlacAsync(autoEncode: autoEncode)
        }
    }

    public func generateAndQueueSampleFlacToFlacAsync(autoEncode: Bool = true) async {
        let flacURL = await Task.detached(priority: .utility) { () -> URL? in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftFLACStudioSamples")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("chirp_source_fast.flac")

            let sr = 44_100
            let n = 44_100
            let full = 32_768.0
            var l = [Int32](repeating: 0, count: n)
            var r = [Int32](repeating: 0, count: n)
            for i in 0..<n {
                let t = Double(i) / Double(sr)
                if i >= 26_000 && i < 31_000 {
                    l[i] = 0; r[i] = 0
                } else {
                    let k = log(10_000.0 / 160.0) / 1.0
                    let ph = 2.0 * .pi * 160.0 * (exp(k * t) - 1.0) / k
                    let env = min(1.0, t / 0.02) * min(1.0, (1.0 - t) / 0.02)
                    l[i] = Int32((env * (0.68 * sin(ph) + 0.18 * sin(2.0 * .pi * 440.0 * t)) * full * 0.8).rounded())
                    r[i] = Int32((env * (0.66 * sin(ph + 0.25) + 0.18 * sin(2.0 * .pi * 660.0 * t)) * full * 0.8).rounded())
                }
            }
            let audio = SwiftFLAC.AudioBuffer(sampleRate: sr, bitsPerSample: 16, channels: [l, r])
            let (baselineFlac, _) = FLACEncoder.encode(
                audio: audio,
                config: EncoderConfig(profile: .fast, subset: true, fixedBlockSize: 4096)
            )
            return (try? baselineFlac.write(to: url, options: .atomic)) != nil ? url : nil
        }.value

        if let flacURL {
            await addFilesAsync([flacURL], autoEncode: autoEncode)
            if let added = items.last { select(added.id) }
        } else {
            statusMessage = "Couldn’t create sample FLAC file."
        }
    }

    // MARK: - Background Worker Helpers

    private nonisolated static func discoverAudioFiles(from urls: [URL]) -> [DiscoveredAudioFile] {
        let supportedExts: Set<String> = ["wav", "wave", "flac", "aiff", "aif", "aifc", "caf", "m4a", "alac"]
        var result: [DiscoveredAudioFile] = []
        let fm = FileManager.default

        func fileSize(_ url: URL) -> Int {
            (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }

        for url in urls {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let child as URL in enumerator {
                        if supportedExts.contains(child.pathExtension.lowercased()) {
                            result.append(DiscoveredAudioFile(url: child, fileBytes: fileSize(child)))
                        }
                    }
                }
            } else if supportedExts.contains(url.pathExtension.lowercased()) {
                result.append(DiscoveredAudioFile(url: url, fileBytes: fileSize(url)))
            }
        }
        return result
    }

    private nonisolated static func resolveOutputURL(
        for sourceURL: URL,
        mode: OutputDestinationMode,
        customDir: URL?
    ) -> URL {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let targetDir: URL
        if mode == .customFolder, let customDir {
            targetDir = customDir
        } else {
            targetDir = sourceURL.deletingLastPathComponent()
        }
        let isSameDir = targetDir.standardizedFileURL == sourceURL.deletingLastPathComponent().standardizedFileURL
        if sourceURL.pathExtension.lowercased() == "flac" && isSameDir {
            return targetDir.appendingPathComponent("\(baseName).swift-flac.flac")
        }
        return targetDir.appendingPathComponent("\(baseName).flac")
    }

    private nonisolated static func performEncodeAndVerify(
        sourceURL: URL,
        outputURL: URL,
        config: EncoderConfig,
        preserveMetadata: Bool,
        verifyLossless: Bool,
        shouldCancel: @escaping @Sendable () -> Bool = { false },
        onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) throws -> EncodeJobReport {
        let start = Date()
        if shouldCancel() { throw CancellationError() }
        onProgress(0.02, "Reading")
        let loaded = try AudioInputReader.read(url: sourceURL)
        let audio = loaded.audio
        if shouldCancel() { throw CancellationError() }

        guard config.supports(sampleRate: audio.sampleRate, bitsPerSample: audio.bitsPerSample) else {
            throw WAVError.unsupportedFormat("Format (\(audio.sampleRate) Hz, \(audio.bitsPerSample)-bit) cannot fit subset frame headers.")
        }

        let metaBlocks = preserveMetadata ? loaded.sourceMetadataBlocks : []
        let (encoded, stats) = try FLACEncoder.encode(
            audio: audio,
            config: config,
            metadataBlocks: metaBlocks,
            progress: { p in
                // Map encoder progress [0...1] into [0.05...0.92] so reading & verification have room.
                let mapped = 0.05 + 0.87 * p.fraction
                onProgress(mapped, p.stage)
            },
            shouldCancel: shouldCancel
        )
        if shouldCancel() { throw CancellationError() }
        onProgress(0.94, "Writing")
        try encoded.write(to: outputURL, options: .atomic)
        let elapsed = Date().timeIntervalSince(start)

        // Single-pass decode + exact sample verification (avoids redundant array equality scan).
        onProgress(0.96, verifyLossless ? "Verifying" : "Inspecting")
        let decoded = try FLACDecoder.decode(data: encoded, verifyMD5: verifyLossless)
        var maxErr: Int64 = 0
        let shapeMatched = decoded.audio.channelCount == audio.channelCount && decoded.audio.frameCount == audio.frameCount
        if verifyLossless && shapeMatched {
            for ch in 0..<audio.channelCount {
                let a = audio.channels[ch]
                let b = decoded.audio.channels[ch]
                for i in 0..<audio.frameCount {
                    let diff = Int64(b[i]) - Int64(a[i])
                    let mag = diff < 0 ? -diff : diff
                    if mag > maxErr { maxErr = mag }
                }
            }
        }
        let verified = verifyLossless ? (shapeMatched && maxErr == 0 && decoded.md5Verified) : decoded.md5Verified
        let snapshot = buildSignalSnapshot(original: audio, decoded: decoded.audio, frames: decoded.frames)

        // Pre-format UI strings once off MainActor.
        let khz = (audio.sampleRate % 1000 == 0)
            ? "\(audio.sampleRate / 1000)k"
            : String(format: "%.1fk", Double(audio.sampleRate) / 1000.0)
        let compactSpecs = "\(khz) · \(audio.bitsPerSample)b · \(audio.channelCount)ch"
        let outStr = ByteFormat.format(stats.outputBytes)
        let srcStr = ByteFormat.format(loaded.sourceFileSize)
        let deltaPct = loaded.sourceFileSize > 0
            ? (Double(stats.outputBytes - loaded.sourceFileSize) / Double(loaded.sourceFileSize)) * 100.0
            : 0.0
        let pcmPct = stats.inputBytes > 0 ? Double(stats.outputBytes) / Double(stats.inputBytes) * 100.0 : 0.0
        let sizeDetail = loaded.sourceFormat == .flac
            ? String(format: "%+.1f%% vs FLAC", deltaPct)
            : String(format: "%.1f%% of PCM", pcmPct)
        let frameWord = stats.frameCount == 1 ? "Frame" : "Frames"
        let blockDetail = stats.minBlockSize == stats.maxBlockSize
            ? "\(stats.minBlockSize) · \(stats.usedVariableBlockSize ? "Var" : "Fixed")"
            : "\(stats.minBlockSize)–\(stats.maxBlockSize) · Var"
        let assigns = stats.channelAssignmentCounts
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "  ")

        return EncodeJobReport(
            outputURL: outputURL,
            sourceFormat: loaded.sourceFormat,
            sourceFileBytes: loaded.sourceFileSize,
            pcmBytes: stats.inputBytes,
            outputBytes: stats.outputBytes,
            sampleRate: audio.sampleRate,
            bitsPerSample: audio.bitsPerSample,
            channelCount: audio.channelCount,
            totalFrames: audio.frameCount,
            elapsedSeconds: elapsed,
            stats: stats,
            streamInfo: decoded.streamInfo,
            decodedFrameCount: decoded.frames.count,
            verifiedBitExact: verified,
            maxSampleError: maxErr,
            md5Verified: decoded.md5Verified,
            profile: config.profile,
            subset: config.subset,
            acceleration: config.acceleration,
            mlMode: config.mlMode,
            signal: snapshot,
            compactSpecsText: compactSpecs,
            outputSizeText: outStr,
            sizeTransitionText: "\(srcStr) → \(outStr)",
            deltaPercentText: String(format: "%+.1f%%", deltaPct),
            sizeDetailText: sizeDetail,
            framingValueText: "\(stats.frameCount) \(frameWord)",
            framingDetailText: blockDetail,
            elapsedText: String(format: "%.2fs", elapsed),
            profileDetailText: "\(config.profile.rawValue.capitalized)\(config.subset ? " · Subset" : " · \(config.acceleration.rawValue)")",
            formatFullText: "\(audio.sampleRate) Hz · \(audio.bitsPerSample)-bit · \(audio.channelCount) ch · \(audio.frameCount) samples",
            spectralDeltaText: String(format: "%.6f dB (0 Hz – %.1f kHz)", snapshot.maxSpectrumDeltaDB, snapshot.nyquistHz / 1000.0),
            stereoSummaryText: assigns
        )
    }

    private nonisolated static func buildSignalSnapshot(
        original: SwiftFLAC.AudioBuffer,
        decoded: SwiftFLAC.AudioBuffer,
        frames: [FLACDecodedFrameInfo]
    ) -> AudioSignalSnapshot {
        let n = original.frameCount
        guard n > 0 else {
            return AudioSignalSnapshot(
                zoomOriginal: [], zoomDecoded: [], spectrumOriginalNorm: [], spectrumDecodedNorm: [],
                frameBars: [], maxSpectrumDeltaDB: 0, nyquistHz: Double(original.sampleRate) / 2.0
            )
        }
        let fullScale = Double(1 << (original.bitsPerSample - 1))
        let invFull = 1.0 / fullScale
        let ch0 = original.channels[0]
        let dec0 = decoded.channels[0]

        // 512-sample zoom (~11–16 ms harmonic cycles) pre-normalized to CGFloat [-1, 1]
        let zoomLen = min(640, n)
        let zoomStart = min(max(0, n / 4), max(0, n - zoomLen))
        var zOrig = [CGFloat](repeating: 0, count: zoomLen)
        var zDec = [CGFloat](repeating: 0, count: zoomLen)
        for i in 0..<zoomLen {
            zOrig[i] = CGFloat(Double(ch0[zoomStart + i]) * invFull)
            zDec[i] = CGFloat(Double(dec0[zoomStart + i]) * invFull)
        }

        // Real Hann-windowed FFT via Accelerate vDSP (power-of-two size up to 8192)
        var fftSize = 256
        while fftSize * 2 <= min(8192, n) { fftSize *= 2 }
        let fftOffset = max(0, (n - fftSize) / 2)
        let specOrig = computeSpectrumDB(samples: ch0, offset: fftOffset, count: fftSize, fullScale: fullScale)
        let specDec = computeSpectrumDB(samples: dec0, offset: fftOffset, count: fftSize, fullScale: fullScale)

        let outBins = min(160, specOrig.count)
        var bOrig = [CGFloat](repeating: 0, count: outBins)
        var bDec = [CGFloat](repeating: 0, count: outBins)
        var maxDelta = 0.0
        let specCount = specOrig.count
        for b in 0..<outBins {
            let k0 = (b * specCount) / outBins
            let nextK = ((b + 1) * specCount) / outBins
            let k1 = max(k0 + 1, nextK)
            var mO = -144.0
            var mD = -144.0
            let upper = min(specCount, k1)
            for k in k0..<upper {
                let vO = specOrig[k]
                let vD = specDec[k]
                if vO > mO { mO = vO }
                if vD > mD { mD = vD }
                let diff = abs(vD - vO)
                if diff > maxDelta { maxDelta = diff }
            }
            // Pre-normalize to [0, 1] over [-144 dB, 0 dB] so Canvas draw does zero clamping/division.
            bOrig[b] = CGFloat(min(1.0, max(0.0, (mO + 144.0) / 144.0)))
            bDec[b] = CGFloat(min(1.0, max(0.0, (mD + 144.0) / 144.0)))
        }

        // Pre-compute normalized frame bars once on background worker (zero string prefix checks on MainActor!).
        let maxBps = Double(max(8, original.bitsPerSample))
        let chCount = max(1, original.channelCount)
        let invN = 1.0 / Double(n)
        var bars: [FrameBarSample] = []
        bars.reserveCapacity(frames.count)
        for (idx, frame) in frames.enumerated() {
            let x0 = CGFloat(Double(frame.startSample) * invN)
            let x1 = CGFloat(Double(frame.startSample + frame.blockSize) * invN)
            let bps = Double(frame.byteSize * 8) / Double(max(1, frame.blockSize * chCount))
            let hNorm = CGFloat(min(1.0, max(0.02, bps / maxBps)))
            let kind: FrameBarSample.Kind
            if frame.subframeTypes.allSatisfy({ $0 == "constant" }) {
                kind = .constant
            } else if frame.subframeTypes.contains(where: { $0.hasPrefix("lpc") }) {
                kind = .lpc
            } else {
                kind = (idx & 1 == 0) ? .fixedEven : .fixedOdd
            }
            bars.append(FrameBarSample(xStartNorm: x0, xEndNorm: x1, heightNorm: hNorm, kind: kind))
        }

        return AudioSignalSnapshot(
            zoomOriginal: zOrig,
            zoomDecoded: zDec,
            spectrumOriginalNorm: bOrig,
            spectrumDecodedNorm: bDec,
            frameBars: bars,
            maxSpectrumDeltaDB: maxDelta,
            nyquistHz: Double(original.sampleRate) / 2.0
        )
    }

    private nonisolated static func computeSpectrumDB(
        samples: [Int32],
        offset: Int,
        count: Int,
        fullScale: Double
    ) -> [Double] {
        let log2n = vDSP_Length(round(log2(Double(count))))
        guard (1 << Int(log2n)) == count, let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else {
            return []
        }
        defer { vDSP_destroy_fftsetupD(setup) }

        var window = [Double](repeating: 0, count: count)
        vDSP_hann_windowD(&window, vDSP_Length(count), Int32(vDSP_HANN_NORM))
        var windowed = [Double](repeating: 0, count: count)
        for i in 0..<count {
            windowed[i] = Double(samples[offset + i]) * window[i]
        }

        let half = count / 2
        var realp = [Double](repeating: 0, count: half)
        var imagp = [Double](repeating: 0, count: half)
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    let cptr = raw.bindMemory(to: DSPDoubleComplex.self).baseAddress!
                    vDSP_ctozD(cptr, 2, &split, 1, vDSP_Length(half))
                }
                vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }

        let norm = fullScale * Double(count) * 0.25
        var out = [Double](repeating: -150, count: half)
        for k in 0..<half {
            let re = (k == 0) ? realp[0] : realp[k]
            let im = (k == 0) ? 0.0 : imagp[k]
            out[k] = 20.0 * log10(max(hypot(re, im) / norm, 1e-8))
        }
        return out
    }

    private nonisolated static func writeSimpleWAV(_ audio: SwiftFLAC.AudioBuffer, to url: URL) -> Bool {
        let ch = audio.channelCount
        let n = audio.frameCount
        let bps = audio.bitsPerSample
        let blockAlign = ch * (bps / 8)
        let dataSize = n * blockAlign
        var out = Data(capacity: 44 + dataSize)
        func u16(_ v: UInt16) { out.append(UInt8(v & 0xFF)); out.append(UInt8((v >> 8) & 0xFF)) }
        func u32(_ v: UInt32) {
            out.append(UInt8(v & 0xFF)); out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8((v >> 16) & 0xFF)); out.append(UInt8((v >> 24) & 0xFF))
        }
        out.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + dataSize)); out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8); u32(16); u16(1); u16(UInt16(ch))
        u32(UInt32(audio.sampleRate)); u32(UInt32(audio.sampleRate * blockAlign)); u16(UInt16(blockAlign)); u16(UInt16(bps))
        out.append(contentsOf: "data".utf8); u32(UInt32(dataSize))
        for i in 0..<n {
            for c in 0..<ch {
                let s = audio.channels[c][i]
                for b in 0..<(bps / 8) { out.append(UInt8(truncatingIfNeeded: s >> (b * 8))) }
            }
        }
        return (try? out.write(to: url, options: .atomic)) != nil
    }
}

public enum ByteFormat {
    public static func format(_ bytes: Int) -> String {
        if bytes >= 1_000_000 {
            return String(format: "%.2f MB", Double(bytes) / 1_000_000.0)
        } else if bytes >= 1_000 {
            return String(format: "%.1f KB", Double(bytes) / 1_000.0)
        }
        return "\(bytes) B"
    }
}

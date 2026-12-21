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

public struct AudioSignalSnapshot: Sendable {
    public let waveformMin: [Float]
    public let waveformMax: [Float]
    public let zoomOriginal: [Float]
    public let zoomDecoded: [Float]
    public let spectrumOriginalDB: [Float]
    public let spectrumDecodedDB: [Float]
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
    public let decodedFrames: [FLACDecodedFrameInfo]
    public let verifiedBitExact: Bool
    public let maxSampleError: Int64
    public let md5Verified: Bool
    public let profile: CompressionProfile
    public let subset: Bool
    public let acceleration: AccelerationMode
    public let mlMode: MLOptimizationMode
    public let signal: AudioSignalSnapshot

    public var durationSeconds: Double {
        sampleRate > 0 ? Double(totalFrames) / Double(sampleRate) : 0
    }

    public var compressionPercentOfPCM: Double {
        pcmBytes > 0 ? Double(outputBytes) / Double(pcmBytes) * 100.0 : 0
    }

    /// Relative change against the source file size (especially meaningful for FLAC -> FLAC).
    public var deltaPercentVsSource: Double {
        sourceFileBytes > 0 ? (Double(outputBytes - sourceFileBytes) / Double(sourceFileBytes)) * 100.0 : 0
    }

    public var bytesSavedVsSource: Int {
        sourceFileBytes - outputBytes
    }
}

public enum EncodeJobState: Sendable {
    case queued
    case reading
    case encoding(startedAt: Date)
    case verifying
    case completed(EncodeJobReport)
    case failed(String)

    public var isRunning: Bool {
        switch self {
        case .reading, .encoding, .verifying: return true
        default: return false
        }
    }

    public var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    public var report: EncodeJobReport? {
        if case .completed(let r) = self { return r }
        return nil
    }
}

@MainActor
@Observable
public final class AudioJobItem: Identifiable {
    public let id = UUID()
    public let sourceURL: URL
    public let sourceExtension: String
    public var sourceFormatLabel: String
    public var sourceFileBytes: Int
    public var sampleRate: Int?
    public var bitsPerSample: Int?
    public var channelCount: Int?
    public var state: EncodeJobState = .queued

    public var fileName: String { sourceURL.lastPathComponent }
    public var isFlacSource: Bool { sourceExtension.lowercased() == "flac" }

    public init(url: URL) {
        self.sourceURL = url
        self.sourceExtension = url.pathExtension.lowercased()
        self.sourceFormatLabel = url.pathExtension.isEmpty ? "AUDIO" : url.pathExtension.uppercased()
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        self.sourceFileBytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }
}

@MainActor
@Observable
public final class EncoderStore {
    // Queue & Selection
    public var items: [AudioJobItem] = []
    public var selectedItemID: UUID? = nil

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
    private var audioPlayer: AVAudioPlayer? = nil

    public init() {}

    public var selectedItem: AudioJobItem? {
        guard let id = selectedItemID else { return items.first }
        return items.first { $0.id == id }
    }

    public var totalCompletedCount: Int {
        items.filter { $0.state.isCompleted }.count
    }

    public var totalSourceBytesCompleted: Int {
        items.compactMap { $0.state.report?.sourceFileBytes }.reduce(0, +)
    }

    public var totalOutputBytesCompleted: Int {
        items.compactMap { $0.state.report?.outputBytes }.reduce(0, +)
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

    public func addFiles(_ urls: [URL], autoEncode: Bool = false) {
        let supportedExts: Set<String> = ["wav", "wave", "flac", "aiff", "aif", "aifc", "caf", "m4a", "alac"]
        var resolved: [URL] = []

        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let child as URL in enumerator {
                        if supportedExts.contains(child.pathExtension.lowercased()) {
                            resolved.append(child)
                        }
                    }
                }
            } else if supportedExts.contains(url.pathExtension.lowercased()) {
                resolved.append(url)
            }
        }

        for url in resolved {
            if !items.contains(where: { $0.sourceURL.standardizedFileURL == url.standardizedFileURL }) {
                let item = AudioJobItem(url: url)
                items.append(item)
                if selectedItemID == nil {
                    selectedItemID = item.id
                }
            }
        }

        if autoEncode && !resolved.isEmpty && !isEncodingBatch {
            encodePending()
        }
    }

    public func removeItem(_ item: AudioJobItem) {
        if playingItemID == item.id {
            stopPlayback()
        }
        items.removeAll { $0.id == item.id }
        if selectedItemID == item.id {
            selectedItemID = items.first?.id
        }
    }

    public func clearCompleted() {
        items.removeAll { $0.state.isCompleted }
        if let sel = selectedItemID, !items.contains(where: { $0.id == sel }) {
            selectedItemID = items.first?.id
        }
    }

    public func cancelEncoding() {
        batchTask?.cancel()
        batchTask = nil
        isEncodingBatch = false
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
        guard !isEncodingBatch else { return }
        for item in items {
            item.state = .queued
        }
        runQueue(items)
    }

    public func encodeSingle(_ item: AudioJobItem) {
        guard !item.state.isRunning else { return }
        item.state = .queued
        runQueue([item])
    }

    private func runQueue(_ targets: [AudioJobItem]) {
        isEncodingBatch = true
        let config = activeConfigSnapshot
        let keepMeta = preserveMetadata
        let doVerify = verifyLossless
        let mode = outputMode
        let customDir = customOutputDirectory

        batchTask = Task {
            for item in targets {
                if Task.isCancelled { break }
                item.state = .reading
                let srcURL = item.sourceURL
                let outURL = Self.resolveOutputURL(for: srcURL, mode: mode, customDir: customDir)

                do {
                    item.state = .encoding(startedAt: Date())
                    let report = try await Task.detached(priority: .userInitiated) {
                        try Self.performEncodeAndVerify(
                            sourceURL: srcURL,
                            outputURL: outURL,
                            config: config,
                            preserveMetadata: keepMeta,
                            verifyLossless: doVerify
                        )
                    }.value
                    item.sourceFormatLabel = report.sourceFormat.displayName
                    item.sampleRate = report.sampleRate
                    item.bitsPerSample = report.bitsPerSample
                    item.channelCount = report.channelCount
                    item.sourceFileBytes = report.sourceFileBytes
                    item.state = .completed(report)
                } catch {
                    item.state = .failed("Couldn’t encode \"\(item.fileName)\". \(error)")
                }
            }
            isEncodingBatch = false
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

    // MARK: - Built-in Proof Wave & FLAC -> FLAC Generators

    public func generateAndQueueHarmonicWave(autoEncode: Bool = true) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftFLACStudioSamples")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wavURL = dir.appendingPathComponent("harmonic_chord_24bit.wav")

        let sr = 48_000
        let bps = 24
        let n = 48_000 // 1.0 s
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
        if writeSimpleWAV(audio, to: wavURL) {
            addFiles([wavURL], autoEncode: autoEncode)
            if let item = items.last { selectedItemID = item.id }
        }
    }

    public func generateAndQueueSampleFlacToFlac(autoEncode: Bool = true) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftFLACStudioSamples")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let flacURL = dir.appendingPathComponent("chirp_source_fast.flac")

        // Create a standard fixed-blocksize fast FLAC as a realistic source for FLAC -> FLAC re-compression.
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
        do {
            try baselineFlac.write(to: flacURL, options: .atomic)
            addFiles([flacURL], autoEncode: autoEncode)
            if let item = items.last { selectedItemID = item.id }
        } catch {
            statusMessage = "Couldn’t create sample FLAC file."
        }
    }

    // MARK: - Background Worker Implementation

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
        verifyLossless: Bool
    ) throws -> EncodeJobReport {
        let start = Date()
        let loaded = try AudioInputReader.read(url: sourceURL)
        let audio = loaded.audio

        guard config.supports(sampleRate: audio.sampleRate, bitsPerSample: audio.bitsPerSample) else {
            throw WAVError.unsupportedFormat("Format (\(audio.sampleRate) Hz, \(audio.bitsPerSample)-bit) cannot fit subset frame headers.")
        }

        let metaBlocks = preserveMetadata ? loaded.sourceMetadataBlocks : []
        let (encoded, stats) = FLACEncoder.encode(audio: audio, config: config, metadataBlocks: metaBlocks)
        try encoded.write(to: outputURL, options: .atomic)
        let elapsed = Date().timeIntervalSince(start)

        // Decode with pure-Swift RFC 9639 decoder for verification + per-frame/spectral proof.
        let decoded = try FLACDecoder.decode(data: encoded, verifyMD5: verifyLossless)
        var maxErr: Int64 = 0
        if verifyLossless {
            for ch in 0..<audio.channelCount {
                for i in 0..<audio.frameCount {
                    let e = abs(Int64(decoded.audio.channels[ch][i]) - Int64(audio.channels[ch][i]))
                    if e > maxErr { maxErr = e }
                }
            }
        }
        let verified = verifyLossless ? (maxErr == 0 && decoded.md5Verified && decoded.audio.channels == audio.channels) : decoded.md5Verified
        let snapshot = buildSignalSnapshot(original: audio, decoded: decoded.audio)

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
            decodedFrames: decoded.frames,
            verifiedBitExact: verified,
            maxSampleError: maxErr,
            md5Verified: decoded.md5Verified,
            profile: config.profile,
            subset: config.subset,
            acceleration: config.acceleration,
            mlMode: config.mlMode,
            signal: snapshot
        )
    }

    private nonisolated static func buildSignalSnapshot(original: SwiftFLAC.AudioBuffer, decoded: SwiftFLAC.AudioBuffer) -> AudioSignalSnapshot {
        let n = original.frameCount
        guard n > 0 else {
            return AudioSignalSnapshot(
                waveformMin: [], waveformMax: [], zoomOriginal: [], zoomDecoded: [],
                spectrumOriginalDB: [], spectrumDecodedDB: [], maxSpectrumDeltaDB: 0,
                nyquistHz: Double(original.sampleRate) / 2.0
            )
        }
        let fullScale = Double(1 << (original.bitsPerSample - 1))
        let ch0 = original.channels[0]
        let dec0 = decoded.channels[0]

        // 240-bucket overview envelope
        let buckets = min(240, n)
        var wMin = [Float](repeating: 0, count: buckets)
        var wMax = [Float](repeating: 0, count: buckets)
        for b in 0..<buckets {
            let i0 = b * n / buckets
            let i1 = max(i0 + 1, (b + 1) * n / buckets)
            var lo: Int32 = Int32.max
            var hi: Int32 = Int32.min
            for i in i0..<min(n, i1) {
                let s = dec0[i]
                if s < lo { lo = s }
                if s > hi { hi = s }
            }
            wMin[b] = Float(Double(lo) / fullScale)
            wMax[b] = Float(Double(hi) / fullScale)
        }

        // 768-sample zoom (~16 ms at 48 kHz = ~3.5 harmonic cycles)
        let zoomLen = min(768, n)
        let zoomStart = min(max(0, n / 4), max(0, n - zoomLen))
        var zOrig = [Float](repeating: 0, count: zoomLen)
        var zDec = [Float](repeating: 0, count: zoomLen)
        for i in 0..<zoomLen {
            zOrig[i] = Float(Double(ch0[zoomStart + i]) / fullScale)
            zDec[i] = Float(Double(dec0[zoomStart + i]) / fullScale)
        }

        // Real Hann-windowed FFT via Accelerate vDSP (power-of-two size up to 8192)
        var fftSize = 256
        while fftSize * 2 <= min(8192, n) { fftSize *= 2 }
        let fftOffset = max(0, (n - fftSize) / 2)
        let specOrig = computeSpectrumDB(samples: ch0, offset: fftOffset, count: fftSize, fullScale: fullScale)
        let specDec = computeSpectrumDB(samples: dec0, offset: fftOffset, count: fftSize, fullScale: fullScale)

        let outBins = min(180, specOrig.count)
        var bOrig = [Float](repeating: -140, count: outBins)
        var bDec = [Float](repeating: -140, count: outBins)
        var maxDelta = 0.0
        let specCount = specOrig.count
        for b in 0..<outBins {
            let k0 = (b * specCount) / outBins
            let nextK = ((b + 1) * specCount) / outBins
            let k1 = max(k0 + 1, nextK)
            var mO = -160.0
            var mD = -160.0
            let upper = min(specCount, k1)
            for k in k0..<upper {
                let vO = specOrig[k]
                let vD = specDec[k]
                if vO > mO { mO = vO }
                if vD > mD { mD = vD }
                let diff = abs(vD - vO)
                if diff > maxDelta { maxDelta = diff }
            }
            bOrig[b] = Float(mO)
            bDec[b] = Float(mD)
        }

        return AudioSignalSnapshot(
            waveformMin: wMin,
            waveformMax: wMax,
            zoomOriginal: zOrig,
            zoomDecoded: zDec,
            spectrumOriginalDB: bOrig,
            spectrumDecodedDB: bDec,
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

    private func writeSimpleWAV(_ audio: SwiftFLAC.AudioBuffer, to url: URL) -> Bool {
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

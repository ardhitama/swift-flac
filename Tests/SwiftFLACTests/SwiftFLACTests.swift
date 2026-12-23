import Foundation
import Testing
@testable import SwiftFLAC

@Test func md5MatchesRFC1321Vectors() {
    func hex(_ s: String) -> String {
        var md5 = MD5()
        md5.update(Array(s.utf8))
        return md5.finalize().map { String(format: "%02x", $0) }.joined()
    }
    #expect(hex("") == "d41d8cd98f00b204e9800998ecf8427e")
    #expect(hex("abc") == "900150983cd24fb0d6963f7d28e17f72")
    #expect(hex("The quick brown fox jumps over the lazy dog") == "9e107d9d372bb6826bd81d3542a419d6")
}

@Test func crc8AndCRC16MatchKnownVectors() {
    // Frame header prefix for known stream.
    let bytes: [UInt8] = Array("123456789".utf8)
    // CRC-8/SMBUS (poly 0x07, init 0x00, no refin/refout/xorout) check value is 0xF4.
    #expect(FLACCRC.crc8(bytes) == 0xF4)
    // CRC-16/BUYPASS (poly 0x8005, init 0x0000, no refin/refout/xorout) check value is 0xFEE8.
    #expect(FLACCRC.crc16(bytes) == 0xFEE8)
}

@Test func compactQuantizedPreservesExactResiduals() {
    let n = 512
    let samples: [Int32] = (0..<n).map { i in
        Int32(12000.0 * sin(Double(i) * 0.13) + 4000.0 * cos(Double(i) * 0.37))
    }
    // Even coefficients with shift = 10 and overly wide precision = 15 should compact cleanly without changing a single residual.
    let raw = QuantizedLPC(order: 4, precision: 15, shift: 10, coeffs: [1024, -512, 256, -128])
    let compacted = LPCSolver.compactQuantized(raw)
    #expect(compacted.shift == 3)
    #expect(compacted.precision == 5)
    #expect(compacted.coeffs == [8, -4, 2, -1])

    var rBefore = [Int32]()
    var rAfter = [Int32]()
    samples.withUnsafeBufferPointer { sPtr in
        #expect(LPCSolver.computeResiduals(samples: sPtr, count: n, qlp: raw, into: &rBefore))
        #expect(LPCSolver.computeResiduals(samples: sPtr, count: n, qlp: compacted, into: &rAfter))
    }
    #expect(rBefore == rAfter)
}

@Test func covarianceAllOrdersProducesValidDecreasingError() {
    let n = 1024
    let samples: [Int32] = (0..<n).map { i in
        Int32(15000.0 * sin(Double(i) * 0.11) + 7000.0 * sin(Double(i) * 0.29) + 3000.0 * cos(Double(i) * 0.61))
    }
    let (coeffsList, errors) = samples.withUnsafeBufferPointer {
        LPCSolver.covarianceAllOrders(samples: $0, count: n, maxOrder: 12)
    }
    #expect(coeffsList.count == 12)
    #expect(errors.count == 12)
    // Error must be non-increasing as order grows, and order 6+ should explain 3 sinusoids nearly exactly.
    for i in 1..<errors.count {
        #expect(errors[i] <= errors[i - 1] + 1e-6)
    }
    #expect(errors[5] < errors[0] * 0.01)
}

@Test func riceSignedRawBitsEdgeCases() {
    #expect(RiceCoder.signedRawBits(minVal: 0, maxVal: 0) == 0)
    #expect(RiceCoder.signedRawBits(minVal: -1, maxVal: 0) == 1)
    #expect(RiceCoder.signedRawBits(minVal: 0, maxVal: 1) == 2)
    #expect(RiceCoder.signedRawBits(minVal: -128, maxVal: 127) == 8)
    #expect(RiceCoder.signedRawBits(minVal: -129, maxVal: 0) == 9)
    #expect(RiceCoder.signedRawBits(minVal: 0, maxVal: 128) == 9)
    #expect(RiceCoder.signedRawBits(minVal: Int32.min, maxVal: 0) == 32)
}

@Test func isolatedLeadingImpulseUsesShortLPCWarmup() {
    let samples: [Int64] = [30_001] + Array(repeating: 0, count: 256)
    func encode(order: Int) -> EncodedSubframe {
        samples.withUnsafeBufferPointer {
            SubframeEncoder.encodeOptimal(samples: $0, count: $0.count, bps: 16,
                config: EncoderConfig(profile: .ultra, maxLPCOrder: order), sampleRate: 44_100)
        }
    }
    let subframe = encode(order: 1)
    #expect(subframe.totalBits < encode(order: 0).totalBits)
    guard case .lpc(let predictor, let warmup, let residuals, _) = subframe.payload else {
        Issue.record("Expected one warm-up sample followed by an all-zero residual partition")
        return
    }
    #expect(predictor.coeffs == [0])
    #expect(predictor.precision == 1)
    #expect(warmup == [30_001])
    #expect(residuals == [Int32](repeating: 0, count: 256))
    var writer = BitWriter()
    subframe.write(to: &writer)
    #expect(writer.totalBits == subframe.totalBits)
}

@Test func roundTripViaReferenceFLAC() throws {
    let environment = ProcessInfo.processInfo.environment
    let reference = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("../flac/build/src/flac/flac").standardizedFileURL
    let path = (environment["PATH"] ?? "").split(separator: ":").map {
        URL(fileURLWithPath: String($0)).appendingPathComponent("flac")
    }
    let binaries = environment["FLAC_BIN"].map { [URL(fileURLWithPath: $0)] } ?? ([reference] + path)
    let flacBin = try #require(binaries.first { FileManager.default.isExecutableFile(atPath: $0.path) },
                               "Install flac or set FLAC_BIN to the reference executable")

    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("swift-flac-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 1. Silence + sharp impulse burst (tests constant run merging + variable block size + escape coding).
    var burstL = [Int32](repeating: 0, count: 40_000)
    var burstR = [Int32](repeating: 0, count: 40_000)
    for i in 12_000..<12_512 {
        let t = Double(i - 12_000)
        burstL[i] = Int32(25_000.0 * sin(2.0 * .pi * t / 17.3) * exp(-t / 120.0))
        burstR[i] = Int32(22_000.0 * sin(2.0 * .pi * t / 17.3 + 0.4) * exp(-t / 120.0))
    }
    let burstAudio = AudioBuffer(sampleRate: 44_100, bitsPerSample: 16, channels: [burstL, burstR])

    // 2. Wasted-bits 24-bit stereo (bottom 6 bits zero).
    let n = 8192
    var wL = [Int32](repeating: 0, count: n)
    var wR = [Int32](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / 48_000.0
        wL[i] = (Int32(100_000.0 * sin(2.0 * .pi * 440.0 * t)) << 6)
        wR[i] = (Int32(95_000.0 * sin(2.0 * .pi * 440.0 * t + 0.1) + 5_000.0 * cos(2.0 * .pi * 1320.0 * t)) << 6)
    }
    let wastedAudio = AudioBuffer(sampleRate: 48_000, bitsPerSample: 24, channels: [wL, wR])

    // 3. 8-bit mono non-standard sample rate (11025 Hz) with short tail.
    var m8 = [Int32](repeating: 0, count: 5000)
    for i in 0..<5000 {
        m8[i] = Int32(100.0 * sin(Double(i) * 0.15) + 20.0 * cos(Double(i) * 0.41))
    }
    let mono8Audio = AudioBuffer(sampleRate: 11_025, bitsPerSample: 8, channels: [m8])

    // 4. 32-bit stereo with wide side channel (tests Int64 / 33-bit side subframe).
    var s32L = [Int32](repeating: 0, count: 4096)
    var s32R = [Int32](repeating: 0, count: 4096)
    for i in 0..<4096 {
        let t = Double(i) / 48_000.0
        s32L[i] = Int32(1_500_000_000.0 * sin(2.0 * .pi * 300.0 * t))
        s32R[i] = Int32(-1_400_000_000.0 * sin(2.0 * .pi * 300.0 * t + 0.05))
    }
    let wide32Audio = AudioBuffer(sampleRate: 48_000, bitsPerSample: 32, channels: [s32L, s32R])

    let clipped = clippedAudio()
    let (adaptive, adaptiveStats) = FLACEncoder.encode(audio: clipped, config: EncoderConfig(profile: .max))
    let fixed = FLACEncoder.encode(audio: clipped, config: EncoderConfig(profile: .max, fixedBlockSize: 256))
    #expect(adaptiveStats.usedVariableBlockSize)
    #expect(adaptive.count < fixed.data.count)

    var extreme = [Int32](repeating: 0, count: 512)
    extreme[200] = Int32.min
    extreme[201] = 1
    let impulse: [Int32] = [30_001] + Array(repeating: 0, count: 256)
    let cases: [(String, AudioBuffer, EncoderConfig)] = [
        ("dual-mono-impulse", AudioBuffer(sampleRate: 44100, bitsPerSample: 16, channels: [impulse, impulse]),
         EncoderConfig(profile: .ultra, fixedBlockSize: impulse.count)),
        ("clipped-subset", clipped, EncoderConfig(profile: .ultra, subset: true)),
        ("clipped-24", clipped, EncoderConfig(profile: .max)),
        ("forbidden-residual", AudioBuffer(sampleRate: 44100, bitsPerSample: 32, channels: [extreme]),
         EncoderConfig(profile: .fast, maxLPCOrder: 0, fixedBlockSize: 512)),
        ("subset-hires", AudioBuffer(sampleRate: 96000, bitsPerSample: 24,
         channels: [[Int32](repeating: 73, count: 33000)]), EncoderConfig(profile: .max, subset: true)),
        ("subset-short-last", mono8Audio, EncoderConfig(profile: .balanced, subset: true, fixedBlockSize: 2499)),
        ("eight-channel", AudioBuffer(sampleRate: 44100, bitsPerSample: 16,
         channels: (0..<8).map { channel in (0..<257).map { Int32(channel * 256 - $0) } }),
         EncoderConfig(profile: .fast, fixedBlockSize: 256)),
        ("negative-period", AudioBuffer(sampleRate: 44100, bitsPerSample: 16,
         channels: [(0..<1024).map { $0 % 2 == 0 ? 13001 : -13001 }]), EncoderConfig(profile: .max)),

        ("burst-max-var", burstAudio, EncoderConfig(profile: .max)),
        ("burst-subset", burstAudio, EncoderConfig(profile: .balanced, subset: true)),
        ("wasted-24-ultra", wastedAudio, EncoderConfig(profile: .ultra)),
        ("mono8-nonstd-sr", mono8Audio, EncoderConfig(profile: .max)),
        ("mono8-nonstd-sr-subset", mono8Audio, EncoderConfig(profile: .balanced, subset: true)),
        ("quad-4ch", AudioBuffer(sampleRate: 48_000, bitsPerSample: 16, channels: [
            (0..<2048).map { Int32(10000.0 * sin(Double($0) * 0.05)) },
            (0..<2048).map { Int32(9000.0 * sin(Double($0) * 0.05 + 0.2)) },
            (0..<2048).map { Int32(8000.0 * cos(Double($0) * 0.11)) },
            (0..<2048).map { Int32(7000.0 * cos(Double($0) * 0.11 + 0.5)) },
        ]), EncoderConfig(profile: .max)),
        ("wide32-side", wide32Audio, EncoderConfig(profile: .balanced)),
        ("tiny-5-samples", AudioBuffer(sampleRate: 44_100, bitsPerSample: 16, channels: [[1, -2, 3, -4, 5]]), EncoderConfig(profile: .max)),
        ("const-int32-min", AudioBuffer(sampleRate: 48_000, bitsPerSample: 32, channels: [[Int32](repeating: Int32.min, count: 1000)]), EncoderConfig(profile: .max)),
        ("extreme-int32-stereo", AudioBuffer(sampleRate: 48_000, bitsPerSample: 32, channels: [
            (0..<256).map { ($0 & 1) == 0 ? Int32.min : Int32.max },
            (0..<256).map { ($0 & 1) == 0 ? Int32.max : Int32.min },
        ]), EncoderConfig(profile: .fast)),
        ("exact-empty", AudioBuffer(sampleRate: 44_100, bitsPerSample: 16, channels: [[]]), EncoderConfig(profile: .fast)),
    ]

    for (name, audio, cfg) in cases {
        let (encoded, stats) = FLACEncoder.encode(audio: audio, config: cfg)
        let native = try FLACDecoder.decode(data: encoded)
        #expect(native.md5Verified)
        #expect(native.audio.channels == audio.channels, "\(name): native PCM mismatch")
        if cfg.subset {
            #expect(stats.maxBlockSize <= (audio.sampleRate <= 48000 ? 4608 : 16384))
            #expect(stats.minBlockSize >= 192)
        }
        if name == "forbidden-residual" {
            #expect(stats.subframeTypeCounts["verbatim"] == 1)
        }
        if name == "clipped-24" {
            #expect(encoded == adaptive)
        }
        let flacURL = tmpDir.appendingPathComponent("\(name).flac")
        let wavURL = tmpDir.appendingPathComponent("\(name).wav")
        try encoded.write(to: flacURL)

        // Verify via `flac -t` (checks CRC-8, CRC-16, frame parsing, and exact STREAMINFO MD5!).
        let testProc = Process()
        testProc.executableURL = flacBin
        testProc.arguments = ["-t", "-s", flacURL.path]
        let errPipe = Pipe()
        testProc.standardError = errPipe
        try testProc.run()
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        testProc.waitUntilExit()
        #expect(testProc.terminationStatus == 0, "\(name): flac -t failed: \(errText)")

        // Also decode back to WAV and compare every single sample bit-for-bit!
        if audio.frameCount > 0 {
            let decProc = Process()
            decProc.executableURL = flacBin
            decProc.arguments = ["-d", "-s", "-f", flacURL.path, "-o", wavURL.path]
            try decProc.run()
            decProc.waitUntilExit()
            #expect(decProc.terminationStatus == 0, "\(name): flac -d failed")

            let decoded = try WAVReader.read(url: wavURL)
            #expect(decoded.sampleRate == audio.sampleRate)
            #expect(decoded.bitsPerSample == audio.bitsPerSample)
            #expect(decoded.channelCount == audio.channelCount)
            #expect(decoded.frameCount == audio.frameCount)
            #expect(decoded.channels == audio.channels, "\(name): decoded samples differ from original")
        }
    }
}

private func clippedAudio() -> AudioBuffer {
    // Clipping to the positive rail interrupts stretches of 16-bit PCM in a
    // 24-bit container. The two channels leave each plateau a sample apart.
    let channels: [[Int32]] = (0..<2).map { offset in
        (0..<2048).map { i -> Int32 in
            if (i + offset) % 64 < 24 { return 8_388_607 }
            let value = (i * 1973 + offset * 2039) % 65536
            return Int32(value - 32768) << 8
        }
    }
    return AudioBuffer(sampleRate: 48000, bitsPerSample: 24, channels: channels)
}

@Test func predictorBoundsAndPrecision() {
    #expect(RiceCoder.maxValidPartitionOrder(blocksize: 4096, predictorOrder: 4, maxAllowedOrder: 15) == 9)
    #expect(RiceCoder.maxValidPartitionOrder(blocksize: 64, predictorOrder: 32, maxAllowedOrder: 15) == 0)
    #expect(RiceCoder.maxValidPartitionOrder(blocksize: 128, predictorOrder: 0, maxAllowedOrder: 15) == 7)
    let qlp = QuantizedLPC(order: 1, precision: 5, shift: 0, coeffs: [-1])
    #expect(LPCSolver.compactQuantized(qlp).precision == 1)
    let samples: [Int32] = [0, .min, 1]
    var residuals: [Int32] = []
    samples.withUnsafeBufferPointer {
        let ok = LPCSolver.computeResiduals(samples: $0, count: samples.count, qlp: qlp, into: &residuals)
        #expect(!ok)
    }
    samples.map(Int64.init).withUnsafeBufferPointer {
        let ok = LPCSolver.computeResidualsWide(samples: $0, count: samples.count, qlp: qlp, into: &residuals)
        #expect(!ok)
    }
    let subset = EncoderConfig(subset: true)
    #expect(!subset.supports(sampleRate: 65537, bitsPerSample: 16))
    #expect(!subset.supports(sampleRate: 48000, bitsPerSample: 18))
    #expect(subset.supports(sampleRate: 655350, bitsPerSample: 24))
}

/// Independent exhaustive search over every legal partition order, both
/// parameter widths, every k and (where permitted) escape widths.
private func exhaustiveCost(_ samples: [Int32], warmup: Int, escape: Bool) -> Int {
    let n = samples.count + warmup
    var best = Int.max
    for p in 0...15 {
        let count = 1 << p
        let size = n / count
        guard n % count == 0 && size > warmup else { break }
        for header in [4, 5] {
            var bits = 6
            for i in 0..<count {
                let start = max(0, i * size - warmup)
                let part = samples[start..<((i + 1) * size - warmup)]
                var cost = Int.max
                for k in 0..<((1 << header) - 1) {
                    var candidate = part.count * (1 + k)
                    for r in part {
                        let u = r < 0 ? -2 * Int(r) - 1 : 2 * Int(r)
                        candidate += u >> k
                    }
                    cost = min(cost, candidate)
                }
                if escape {
                    let width = RiceCoder.signedRawBits(minVal: part.min()!, maxVal: part.max()!)
                    if width <= 31 { cost = min(cost, 5 + width * part.count) }
                }
                bits += header + cost
            }
            best = min(best, bits)
        }
    }
    return best
}

@Test func riceSearchMatchesExhaustiveCostAndWriter() {
    var state: UInt32 = 9
    for (n, order) in [(1, 0), (31, 3), (64, 0), (64, 4), (96, 11), (128, 32)] {
        for depth in [0, 1, 2, 5, 14, 15, 16, 17, 24, 30, 31, 32] {
            var r = [Int32]()
            for i in order..<n {
                state = state &* 1664525 &+ 1013904223
                let x = Int32(bitPattern: state) >> (32 - depth)
                r.append(i < n / 4 || depth == 0 ? 0 : max(x, -Int32.max))
            }
            for escape in [false, true] {
                let expected = exhaustiveCost(r, warmup: order, escape: escape)
                r.withUnsafeBufferPointer { ptr in
                    let result = RiceCoder.optimize(residuals: ptr, blocksize: n, predictorOrder: order,
                                                    maxPartitionOrder: 15, allowEscape: escape)
                    let estimated = RiceCoder.estimateBits(residuals: ptr, blocksize: n, predictorOrder: order,
                                                           maxPartitionOrder: 15, allowEscape: escape)
                    #expect(result.totalBits == expected)
                    #expect(estimated == expected)
                    var writer = BitWriter()
                    RiceCoder.write(result, residuals: ptr, blocksize: n, predictorOrder: order, to: &writer)
                    #expect(writer.totalBits == expected)
                }
            }
        }
    }
}

@Test func riceSearchIsExactOnUnevenBlocks() {
    // Levels from silence to full scale side by side need many parameters at once, make both
    // methods win somewhere, and overflow 32-bit sums.
    var state: UInt32 = 77
    for (n, order, step) in [(2048, 0, 5), (2048, 12, 11), (1152, 8, 3), (2048, 32, 31)] {
        for part in [16, 256, n] {
            var r = [Int32]()
            for i in order..<n {
                state = state &* 1664525 &+ 1013904223
                let depth = (i / part * step + step) % 33
                r.append(depth == 0 ? 0 : max(Int32(bitPattern: state) >> Int32(32 - depth), -Int32.max))
            }
            let expected = exhaustiveCost(r, warmup: order, escape: true)
            r.withUnsafeBufferPointer { ptr in
                let best = RiceCoder.optimize(residuals: ptr, blocksize: n, predictorOrder: order, maxPartitionOrder: 15)
                #expect(best.totalBits == expected)
                #expect(best.partitions.reduce(6) { $0 + $1.bitCost } == expected)
                #expect(RiceCoder.estimateBitsNearOrder(
                    residuals: ptr, blocksize: n, predictorOrder: order,
                    centerOrder: best.partitionOrder, maxPartitionOrder: 15
                ) == expected)
                var writer = BitWriter()
                RiceCoder.write(best, residuals: ptr, blocksize: n, predictorOrder: order, to: &writer)
                #expect(writer.totalBits == expected)
            }
        }
    }
}

@Test func residualsMatchWideArithmeticAroundTheInt32Limit() {
    // Magnitudes run from well inside 32-bit prediction sums to well past them.
    var state: UInt32 = 5
    func next(_ bits: Int) -> Int32 {
        state = state &* 1664525 &+ 1013904223
        return Int32(bitPattern: state) >> Int32(32 - bits)
    }
    for order in [1, 2, 7, 12, 32] {
        for bits in [8, 16, 20, 24, 32] {
            for precision in [2, 8, 12, 15] {
                var samples = (0..<150).map { _ in next(bits) }
                samples[75] = .min >> Int32(32 - bits)
                let qlp = QuantizedLPC(order: order, precision: precision, shift: precision - 1,
                                       coeffs: (0..<order).map { _ in next(precision) })
                var residuals: [Int32] = []
                var expected: [Int32] = []
                let fits = samples.withUnsafeBufferPointer {
                    LPCSolver.computeResiduals(samples: $0, count: $0.count, qlp: qlp, into: &residuals)
                }
                let wideFits = samples.map(Int64.init).withUnsafeBufferPointer {
                    LPCSolver.computeResidualsWide(samples: $0, count: $0.count, qlp: qlp, into: &expected)
                }
                #expect(fits == wideFits)
                if fits && wideFits { #expect(residuals == expected) }
            }
        }
    }
}

@Test func wavReaderRejectsUnrepresentableRateAndDuplicateData() throws {
    // A single mono 16-bit PCM sample.
    var bytes = Array("RIFF".utf8) + [38, 0, 0, 0] + Array("WAVEfmt ".utf8)
    bytes += [16, 0, 0, 0, 1, 0, 1, 0, 0x44, 0xac, 0, 0, 0x88, 0x58, 1, 0, 2, 0, 16, 0]
    let chunk = Array("data".utf8) + [2, 0, 0, 0, 1, 0]
    bytes += chunk
    let valid = try WAVReader.read(data: Data(bytes))
    #expect(valid.channels == [[1]])
    var badRate = bytes
    badRate.replaceSubrange(24..<28, with: [0, 0, 16, 0])
    #expect(throws: WAVError.self) { try WAVReader.read(data: Data(badRate)) }
    bytes[4] += UInt8(chunk.count)
    #expect(throws: WAVError.self) { try WAVReader.read(data: Data(bytes + chunk)) }
}

@Test func defaultConfigUsesMaximumCompression() {
    let cfg = EncoderConfig()
    #expect(cfg.profile == .ultra)
    #expect(cfg.acceleration == .auto)
    #expect(cfg.mlMode == .auto)
    #expect(cfg.useVariableBlockSize)
    #expect(!cfg.subset)
}

@Test func accelerateKernelsMatchCPUFallback() {
    let n = 1024
    let p = 12
    var samples = [Double](repeating: 0, count: n)
    for i in 0..<n {
        samples[i] = 9000.0 * sin(Double(i) * 0.13) + 3500.0 * cos(Double(i) * 0.41) + Double((i * 197) % 53 - 26)
    }
    let win = ApodizationWindow.blackmanHarris.cachedWeights(count: n)

    var sCPU = [Double](repeating: 0, count: n)
    var sAcc = [Double](repeating: 0, count: n)
    var aCPU = [Double](repeating: 0, count: p + 1)
    var aAcc = [Double](repeating: 0, count: p + 1)
    samples.withUnsafeBufferPointer { sp in
        win.withUnsafeBufferPointer { wp in
            HardwareAccel.windowAndAutocorrelate(samples: sp, window: wp, count: n, maxLag: p,
                                                 windowedScratch: &sCPU, into: &aCPU, mode: .cpu)
            HardwareAccel.windowAndAutocorrelate(samples: sp, window: wp, count: n, maxLag: p,
                                                 windowedScratch: &sAcc, into: &aAcc, mode: .accelerate)
        }
    }
    for lag in 0...p {
        let rel = abs(aCPU[lag] - aAcc[lag]) / max(1.0, abs(aCPU[lag]))
        #expect(rel < 1e-10, "Autoc mismatch at lag \(lag): cpu=\(aCPU[lag]) acc=\(aAcc[lag])")
    }

    // Check weighted normal equations (AMX cblas_dsyrk/dgemv vs CPU scalar).
    let rCount = n - p
    let weights = (0..<rCount).map { 1.0 / Double(1 + ($0 % 17)) }
    var matCPU = [Double](repeating: 0, count: p * p)
    var matAcc = [Double](repeating: 0, count: p * p)
    var rhsCPU = [Double](repeating: 0, count: p)
    var rhsAcc = [Double](repeating: 0, count: p)
    samples.withUnsafeBufferPointer { sp in
        weights.withUnsafeBufferPointer { wp in
            HardwareAccel.accumulateWeightedNormalEquations(
                x: sp.baseAddress!, count: n, order: p, weights: wp.baseAddress!,
                matrixA: &matCPU, rhsB: &rhsCPU, mode: .cpu
            )
            HardwareAccel.accumulateWeightedNormalEquations(
                x: sp.baseAddress!, count: n, order: p, weights: wp.baseAddress!,
                matrixA: &matAcc, rhsB: &rhsAcc, mode: .accelerate
            )
        }
    }
    for j in 0..<p {
        let relB = abs(rhsCPU[j] - rhsAcc[j]) / max(1.0, abs(rhsCPU[j]))
        #expect(relB < 1e-10)
        for k in 0...j {
            let idx = j * p + k
            let relA = abs(matCPU[idx] - matAcc[idx]) / max(1.0, abs(matCPU[idx]))
            #expect(relA < 1e-10)
        }
    }
}

@Test func metalGPUEvaluatorIsBitExactWithCPU() {
    #if canImport(Metal)
    guard HardwareCapabilities.current.hasMetal else { return }
    guard let gpu = MetalQLPEvaluator.shared else {
        Issue.record("Metal is available but the LPC and Rice kernels failed to load")
        return
    }
    var state: UInt32 = 42
    for n in [512, 1024, 2048, 3072, 4096] {
        var samples = [Int32](repeating: 0, count: n)
        for i in 0..<n {
            state = state &* 1664525 &+ 1013904223
            let noise = Int32(bitPattern: state) >> 22
            samples[i] = Int32(8000.0 * sin(Double(i) * 0.09) + 2500.0 * cos(Double(i) * 0.31)) + noise
        }
        // Include varied orders, shifts, zero-shift, negative coeffs, Rice2-scale, and an overflow case.
        let c16: [Int32] = [7500, -6800, 3200, -1100, 400, -200, 120, -80, 50, -30, 20, -15, 10, -8, 5, -3]
        var c32 = [Int32](repeating: 0, count: 32)
        for k in 0..<32 {
            c32[k] = Int32((k % 2 == 0 ? 1 : -1) * (1000 / (k + 1)))
        }
        var cands: [BatchQLPCandidate] = []
        cands.append(BatchQLPCandidate(qlp: QuantizedLPC(order: 1, precision: 2, shift: 0, coeffs: [1]), headerBits: 40))
        cands.append(BatchQLPCandidate(qlp: QuantizedLPC(order: 3, precision: 2, shift: 0, coeffs: [1, 1, -1]), headerBits: 70))
        cands.append(BatchQLPCandidate(qlp: QuantizedLPC(order: 6, precision: 2, shift: 0, coeffs: [1, 1, 0, -1, -1, 1]), headerBits: 120))
        cands.append(BatchQLPCandidate(qlp: QuantizedLPC(order: 8, precision: 12, shift: 10, coeffs: [1800, -1100, 350, -120, 45, -20, 10, -5]), headerBits: 250))
        cands.append(BatchQLPCandidate(qlp: QuantizedLPC(order: 16, precision: 15, shift: 12, coeffs: c16), headerBits: 520))
        cands.append(BatchQLPCandidate(qlp: QuantizedLPC(order: 32, precision: 15, shift: 13, coeffs: c32), headerBits: 1050))
        // Add 64 varied high-order candidates (including Rice2-triggering large-residual filters) to stress GPU warps.
        for extra in 0..<64 {
            let ord = 2 + (extra % 24)
            var taps = [Int32](repeating: 0, count: ord)
            for k in 0..<ord {
                state = state &* 1664525 &+ 1013904223
                taps[k] = Int32(bitPattern: state) >> 20
            }
            let sh = extra % 13
            cands.append(BatchQLPCandidate(qlp: QuantizedLPC(order: ord, precision: 13, shift: sh, coeffs: taps), headerBits: 100 + ord * 20))
        }
        // Also test a candidate that triggers RFC 9639 Int32.min / overflow rejection.
        var extremeSamples = samples
        extremeSamples[99] = 0
        extremeSamples[100] = Int32.min
        extremeSamples[101] = 1
        let forbidCand = [BatchQLPCandidate(qlp: QuantizedLPC(order: 1, precision: 1, shift: 0, coeffs: [-1]), headerBits: 40)]

        for escape in [false, true] {
            let cpuRes = HardwareAccel.evaluateQLPBatch(
                samples: samples, candidates: cands, maxPartitionOrder: 12, allowEscape: escape, mode: .cpu
            )
            let gpuRes = gpu.evaluateBatch(
                samples: samples, candidates: cands, maxPartitionOrder: 12, allowEscape: escape
            )
            #expect(gpuRes == cpuRes, "GPU vs CPU mismatch for n=\(n), escape=\(escape)")

            let cpuEx = HardwareAccel.evaluateQLPBatch(
                samples: extremeSamples, candidates: forbidCand, maxPartitionOrder: 8, allowEscape: escape, mode: .cpu
            )
            let gpuEx = gpu.evaluateBatch(
                samples: extremeSamples, candidates: forbidCand, maxPartitionOrder: 8, allowEscape: escape
            )
            #expect(gpuEx == cpuEx, "GPU vs CPU mismatch on forbidden Int32.min residual")
            #expect(gpuEx?[0].valid == false)
        }
    }
    // Exercise both halves of the SIMD-group reduction with 32-bit
    // residuals. Sharp changes in scale force a partitioned Rice optimum.
    let raw = BatchQLPCandidate(qlp: QuantizedLPC(order: 1, precision: 1, shift: 0, coeffs: [0]),
                                headerBits: 50)
    for width in [8, 16, 33, 2048] {
        let samples: [Int32] = (0..<(width * 16)).map { i in
            if (i / width).isMultiple(of: 2) { return 0 }
            return i.isMultiple(of: 2) ? Int32.max : -Int32.max
        }
        let cpu = HardwareAccel.evaluateQLPBatch(samples: samples, candidates: [raw],
            maxPartitionOrder: 15, allowEscape: true, mode: .cpu)
        let metal = gpu.evaluateBatch(samples: samples, candidates: [raw],
            maxPartitionOrder: 15, allowEscape: true)
        #expect(metal == cpu)
    }
    #endif
}

@Test(arguments: [4096, 16_384])
func ultraKeepsTheSmallerFitAndVerifiesTheResult(blockSize: Int) throws {
    let pcm: [Int32] = (0..<blockSize).map { i in
        let phase = Double(i) * 0.087
        return Int32(14000 * sin(phase) + 9000 * cos(phase * 1.73))
    }
    let audio = AudioBuffer(sampleRate: 44100, bitsPerSample: 16, channels: [pcm])
    let config = EncoderConfig(profile: .ultra, fixedBlockSize: pcm.count, mlMode: .optimize)
    func payloadBytes(_ finalFit: Bool, backend: AccelerationMode = .auto) -> Int {
        var settings = config
        settings.acceleration = backend
        settings.refineFinalModels = finalFit
        return pcm.map(Int64.init).withUnsafeBufferPointer {
            let sub = SubframeEncoder.encodeOptimal(samples: $0, count: $0.count, bps: 16,
                                                      config: settings, sampleRate: 44100)
            return (sub.totalBits + 7) / 8
        }
    }
    let encoded = FLACEncoder.encode(audio: audio, config: config)
    // STREAMINFO with magic (42), fixed frame header (6) and footer (2).
    #expect(encoded.data.count == 50 + min(payloadBytes(false), payloadBytes(true)))
    if blockSize >= 16_384 {
        #expect(encoded.data.count <= 50 + payloadBytes(false, backend: .cpu))
    }
    let decoded = try FLACDecoder.decode(data: encoded.data)
    #expect(decoded.audio.channels == audio.channels)
    #expect(decoded.md5Verified)
}

@Test(arguments: [AccelerationMode.auto, .cpu])
func boundarySearchShrinksSubsetSweeps(acceleration: AccelerationMode) throws {
    // The best block length changes all along a sweep, so its frame boundaries fall on no grid.
    // Splitting, merging and nudging frames one by one (1.0.3) stopped at 4669 bytes.
    let n = 12_000
    let pcm: [Int32] = (0..<n).map { i in
        let t = Double(i) / Double(n)
        let cycles = (50 * t + 3950 * t * t / 2) * Double(n) / 44_100
        return Int32((20_000 * sin(2 * .pi * cycles)).rounded())
    }
    let audio = AudioBuffer(sampleRate: 44_100, bitsPerSample: 16, channels: [pcm])
    let encoded = FLACEncoder.encode(audio: audio, config: EncoderConfig(subset: true, acceleration: acceleration))
    #expect(encoded.data.count < 4580)
    #expect(encoded.stats.maxBlockSize <= 4608)
    let decoded = try FLACDecoder.decode(data: encoded.data)
    #expect(decoded.md5Verified)
    #expect(decoded.audio.channels == audio.channels)
}

@Test func mlOptimizerAndAdvisorProduceValidImprovedModels() {
    let n = 2048
    // Decaying multi-tone with occasional outlier impulses (where L1/Rice entropy diverges from L2).
    var samples = [Int32](repeating: 0, count: n)
    for i in 0..<n {
        let env = exp(-Double(i) / 700.0)
        var v = Int32(env * (12000.0 * sin(Double(i) * 0.17) + 5000.0 * cos(Double(i) * 0.43)))
        if i % 256 == 100 { v &+= 4000 }
        samples[i] = v
    }
    let feats = SubframeFeatures.extract(samples: samples.map(Double.init), bps: 16)
    #expect(feats.featureVector.count == 12)
    #expect(feats.energyDecayRatio > 2.0)

    let advisor = AdaptiveMLAdvisor()
    let advice = advisor.adviseSubframe(features: feats, maxLPCOrder: 16, profile: .ultra)
    #expect(!advice.skipDeepLPC)
    #expect(advice.enableGradientRiceOptimization)

    let fit = samples.withUnsafeBufferPointer {
        LPCSolver.covarianceFit(samples: $0, count: n, maxOrder: 12, accelMode: .auto)
    }
    #expect(fit.coeffsByOrder.count == 12)
    let mlOut = samples.withUnsafeBufferPointer {
        MLOptimizer.optimizeLPCForRiceEntropy(
            samples: $0, count: n, initialCoeffs: fit.coeffsByOrder[7],
            choleskyFactor: fit.factor, maxPartitionOrder: 8, allowEscape: true, steps: 20
        )
    }
    #expect(!mlOut.models.isEmpty)
    #expect(mlOut.fisherFactor != nil)
}

@Test func pureSwiftFLACDecoderAndFlacToFlacReencodeAreBitExact() throws {
    // Rich stereo 24-bit harmonic chord + silence + impulse burst to exercise CONSTANT,
    // FIXED, LPC, wasted bits, mid-side/left-side/right-side stereo, and variable blocksize.
    let n = 16_384
    var left = [Int32](repeating: 0, count: n)
    var right = [Int32](repeating: 0, count: n)
    for i in 0..<n {
        if i >= 6_000 && i < 8_000 {
            left[i] = 0
            right[i] = 0
        } else if i >= 8_000 && i < 8_512 {
            let t = Double(i - 8_000)
            left[i] = Int32(3_200_000.0 * sin(2.0 * .pi * t / 11.7) * exp(-t / 90.0))
            right[i] = Int32(2_900_000.0 * cos(2.0 * .pi * t / 13.1) * exp(-t / 95.0))
        } else {
            let t = Double(i) / 48_000.0
            let env = 0.5 + 0.5 * sin(2.0 * .pi * 0.8 * t)
            let sL = 1_800_000.0 * sin(2.0 * .pi * 220.0 * t)
                + 900_000.0 * sin(2.0 * .pi * 440.0 * t + 0.2)
                + 450_000.0 * sin(2.0 * .pi * 660.0 * t - 0.1)
            let sR = 1_750_000.0 * sin(2.0 * .pi * 220.0 * t + 0.08)
                + 850_000.0 * sin(2.0 * .pi * 440.0 * t + 0.35)
                + 420_000.0 * sin(2.0 * .pi * 880.0 * t)
            left[i] = Int32(env * sL) & ~0x3 // 2 wasted LSBs
            right[i] = Int32(env * sR) & ~0x3
        }
    }
    let original = AudioBuffer(sampleRate: 48_000, bitsPerSample: 24, channels: [left, right])

    // Attach a fake VORBIS_COMMENT metadata block to verify metadata preservation on FLAC -> FLAC.
    let vendor = Array("swift-flac-test".utf8)
    let vorbisPayload: [UInt8] = [
        UInt8(vendor.count & 0xFF), UInt8((vendor.count >> 8) & 0xFF), 0, 0,
    ] + vendor + [0, 0, 0, 0]
    let commentBlock = FLACMetadataBlock(type: 4, payload: vorbisPayload)

    // Gen 1: Encode with fast profile + metadata block, decode with pure-Swift FLACDecoder.
    let (gen1Data, _) = FLACEncoder.encode(
        audio: original,
        config: EncoderConfig(profile: .fast, subset: true),
        metadataBlocks: [commentBlock]
    )
    let gen1Decoded = try FLACDecoder.decode(data: gen1Data, verifyMD5: true)
    #expect(gen1Decoded.md5Verified)
    #expect(gen1Decoded.audio.sampleRate == original.sampleRate)
    #expect(gen1Decoded.audio.bitsPerSample == original.bitsPerSample)
    #expect(gen1Decoded.audio.channels == original.channels)
    #expect(gen1Decoded.metadataBlocks == [commentBlock])
    #expect(!gen1Decoded.frames.isEmpty)

    // Gen 2: FLAC -> FLAC re-encode using highest compression (ultra default) with metadata preserved.
    let (gen2Data, gen2Stats, _) = try FLACEncoder.reencode(
        flacData: gen1Data,
        config: EncoderConfig(profile: .max),
        preserveMetadata: true
    )
    #expect(gen2Data.count < gen1Data.count)
    #expect(gen2Stats.outputBytes == gen2Data.count)

    let gen2Decoded = try FLACDecoder.decode(data: gen2Data, verifyMD5: true)
    #expect(gen2Decoded.md5Verified)
    #expect(gen2Decoded.streamInfo.md5 == gen1Decoded.streamInfo.md5)
    #expect(gen2Decoded.audio.channels == original.channels)
    #expect(gen2Decoded.metadataBlocks == [commentBlock])

    // Gen 3: FLAC -> FLAC stripping metadata (default CLI behavior) yields even smaller output with identical PCM.
    let (gen3Data, _, _) = try FLACEncoder.reencode(
        flacData: gen2Data,
        config: EncoderConfig(profile: .max),
        preserveMetadata: false
    )
    #expect(gen3Data.count < gen2Data.count)
    let gen3Decoded = try FLACDecoder.decode(data: gen3Data, verifyMD5: true)
    #expect(gen3Decoded.md5Verified)
    #expect(gen3Decoded.metadataBlocks.isEmpty)
    #expect(gen3Decoded.audio.channels == original.channels)

    // Verify 8-bit, 16-bit, 32-bit, and empty streams decode cleanly in pure Swift too.
    let wide32 = AudioBuffer(sampleRate: 48_000, bitsPerSample: 32, channels: [
        (0..<512).map { ($0 % 2 == 0) ? Int32.min / 2 : Int32.max / 2 },
        (0..<512).map { ($0 % 2 == 0) ? Int32.max / 2 : Int32.min / 2 },
    ])
    let (wideData, _) = FLACEncoder.encode(audio: wide32, config: EncoderConfig(profile: .balanced))
    let wideDecoded = try FLACDecoder.decode(data: wideData, verifyMD5: true)
    #expect(wideDecoded.md5Verified)
    #expect(wideDecoded.audio.channels == wide32.channels)

    // Negative tests: corrupted CRC-16 and corrupted MD5 must be rejected.
    var badCRC16 = gen3Data
    badCRC16[badCRC16.count - 1] ^= 0x01
    #expect(throws: FLACDecodeError.self) {
        _ = try FLACDecoder.decode(data: badCRC16, verifyMD5: true)
    }

    var badMD5 = gen3Data
    badMD5[30] ^= 0xFF // inside STREAMINFO MD5 bytes (offset 26..41)
    #expect(throws: FLACDecodeError.self) {
        _ = try FLACDecoder.decode(data: badMD5, verifyMD5: true)
    }

    // Also verify AudioInputReader auto-detects FLAC files cleanly.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("swift-flac-dec-\(UUID().uuidString).flac")
    try gen2Data.write(to: tmp)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let loaded = try AudioInputReader.read(url: tmp)
    #expect(loaded.sourceFormat == .flac)
    #expect(loaded.audio.channels == original.channels)
    #expect(loaded.sourceMetadataBlocks == [commentBlock])

    // Silence compiler warning on mutated vorbisPayload variable.
    _ = vorbisPayload.count
}

@Test func longStreamEncodingProgressAndCancellation() throws {
    // Exercise the > 500k-sample long-stream path (typical multi-minute song scaling)
    // and verify bit-exactness, live progress reporting, and cooperative cancellation.
    let n = 520_000
    var left = [Int32](repeating: 0, count: n)
    var right = [Int32](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / 44_100.0
        let carrier = sin(2.0 * .pi * 220.0 * t) * 0.55 + sin(2.0 * .pi * 660.0 * t) * 0.25
        let env = (i % 44_100 < 2_000) ? 0.25 : 0.85
        left[i] = Int32((carrier * env * 24_000.0).rounded())
        right[i] = Int32(((carrier * 0.92 + sin(2.0 * .pi * 330.0 * t) * 0.12) * env * 24_000.0).rounded())
    }
    let audio = AudioBuffer(sampleRate: 44_100, bitsPerSample: 16, channels: [left, right])

    final class ProgressBox: @unchecked Sendable {
        let lock = NSLock()
        var fractions: [Double] = []
        func record(_ f: Double) { lock.lock(); fractions.append(f); lock.unlock() }
    }
    let box = ProgressBox()
    let (data, stats) = try FLACEncoder.encode(
        audio: audio,
        config: EncoderConfig(profile: .ultra),
        progress: { box.record($0.fraction) },
        shouldCancel: { false }
    )
    #expect(stats.outputBytes == data.count)
    #expect(data.count < stats.inputBytes)
    #expect(box.fractions.count >= 2)
    #expect(box.fractions.last == 1.0)

    let decoded = try FLACDecoder.decode(data: data, verifyMD5: true)
    #expect(decoded.md5Verified)
    #expect(decoded.audio.channels == audio.channels)

    // Verify cooperative cancellation exits promptly with CancellationError.
    final class Counter: @unchecked Sendable {
        let lock = NSLock()
        var calls = 0
        func next() -> Int { lock.lock(); calls += 1; let v = calls; lock.unlock(); return v }
    }
    let counter = Counter()
    #expect(throws: CancellationError.self) {
        _ = try FLACEncoder.encode(
            audio: audio,
            config: EncoderConfig(profile: .ultra),
            shouldCancel: { counter.next() >= 4 }
        )
    }
}

@Test func boxQPAndLowPrecisionQuantizationAreValidAndBetterThanClip() throws {
    // Construct a strongly oscillating harmonic + high-frequency rolloff signal where
    // unconstrained order-16 covariance taps exceed 2.0, triggering Box-QP & Box-Lattice.
    let n = 4096
    var samples = [Int32](repeating: 0, count: n)
    var rng: UInt64 = 0x5EED_CAFE
    for i in 0..<n {
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        let noise = Double(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Double(Int32.max)
        let t = Double(i) / 44_100.0
        let s = sin(2.0 * .pi * 440.0 * t) * 14_000.0
            + sin(2.0 * .pi * 1320.0 * t) * 6_000.0
            + sin(2.0 * .pi * 3100.0 * t) * 3_500.0
            + noise * 180.0
        samples[i] = Int32(s.rounded())
    }

    let fit = samples.withUnsafeBufferPointer {
        LPCSolver.covarianceFit(samples: $0, count: n, maxOrder: 16, accelMode: .accelerate)
    }
    let ord = 16
    let unconst = fit.coeffsByOrder[ord - 1]
    let prec = 6
    let shift = 5
    let scale = Double(1 << shift)
    let lo = -Double(1 << (prec - 1)) / scale
    let hi = Double((1 << (prec - 1)) - 1) / scale

    let boxA = LPCSolver.solveBoxQP(
        matrixA: fit.matrixA, stride: fit.rhsB.count, rhsB: fit.rhsB,
        order: ord, initial: unconst, lo: lo, hi: hi, sweeps: 40
    )
    for v in boxA {
        #expect(v >= lo - 1e-9 && v <= hi + 1e-9)
    }

    // Box-QP objective 0.5 a^T A a - b^T a must be <= naive clamped vector objective.
    func quadObj(_ a: [Double]) -> Double {
        let s = fit.rhsB.count
        var q = 0.0
        for i in 0..<ord {
            q -= fit.rhsB[i] * a[i]
            for j in 0..<ord {
                let row = max(i, j), col = min(i, j)
                q += 0.5 * a[i] * fit.matrixA[row * s + col] * a[j]
            }
        }
        return q
    }
    let clipped = unconst.map { max(lo, min(hi, $0)) }
    #expect(quadObj(boxA) <= quadObj(clipped) + 1e-6)

    // Box-constrained lattice candidates must strictly respect signed `prec`-bit width.
    let qList = LPCSolver.roundWithCovarianceTopK(
        coeffs: boxA, shift: shift, factor: fit.factor, beamWidth: 16, topK: 4, maxPrecision: prec
    )
    #expect(!qList.isEmpty)
    for qlp in qList {
        #expect(qlp.precision <= prec)
        let qmin = -Int32(1 << (qlp.precision - 1))
        let qmax = Int32((1 << (qlp.precision - 1)) - 1)
        for c in qlp.coeffs { #expect(c >= qmin && c <= qmax) }
    }

    // Precision 2..4 must be legal in LPCSolver.quantize and round-trip cleanly.
    for p in 2...4 {
        let q = LPCSolver.quantize(coeffs: unconst, precision: p)
        #expect(q != nil)
        if let q { #expect(q.precision == p) }
    }
}

@Test func whitenedLBFGSGeoMeanIRLSAndGLRChangePointsWork() throws {
    // 2-regime stereo signal with a sharp spectral + stereo-image transition at sample 16_384.
    let n = 32_768
    let cut = 16_384
    var left = [Int32](repeating: 0, count: n)
    var right = [Int32](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / 44_100.0
        if i < cut {
            // Smooth correlated low-frequency harmonic (Mid-Side dominates).
            let s = sin(2.0 * .pi * 220.0 * t) * 18_000.0 + sin(2.0 * .pi * 440.0 * t) * 5_000.0
            left[i] = Int32(s.rounded())
            right[i] = Int32((s * 0.96).rounded())
        } else {
            // Uncorrelated high-frequency dual-tone stereo burst (Independent dominates).
            let sl = sin(2.0 * .pi * 2_400.0 * t) * 15_000.0 + sin(2.0 * .pi * 5_100.0 * t) * 7_000.0
            let sr = cos(2.0 * .pi * 3_100.0 * t) * 16_000.0 - sin(2.0 * .pi * 6_300.0 * t) * 6_000.0
            left[i] = Int32(sl.rounded())
            right[i] = Int32(sr.rounded())
        }
    }
    let audio = AudioBuffer(sampleRate: 44_100, bitsPerSample: 16, channels: [left, right])

    // 1. O(1) Prefix-Sum GLR change-point detector must locate the transition within ±64 samples.
    let glrPoints = MLOptimizer.detectGLRChangePoints(audio: audio, maxCount: 16, minSpacing: 256)
    #expect(!glrPoints.isEmpty)
    #expect(glrPoints.contains { abs($0 - cut) <= 64 }, "glrPoints=\(glrPoints)")

    // 2. GeoMean-128 IRLS & Whitened L-BFGS on a mixed block produce valid finite models + Fisher factors.
    let slice = Array(left[(cut - 2048)..<(cut + 2048)])
    let fit = slice.withUnsafeBufferPointer {
        LPCSolver.covarianceFit(samples: $0, count: slice.count, maxOrder: 16, accelMode: .accelerate)
    }
    let initC = fit.coeffsByOrder[15]
    let geo = slice.withUnsafeBufferPointer {
        LPCSolver.geometricMeanIRLS(samples: $0, count: slice.count, initialCoeffs: initC, partWidth: 128, iterations: 5)
    }
    #expect(geo != nil)
    if let g = geo {
        #expect(g.coeffs.count == 16)
        #expect(g.coeffs.allSatisfy { $0.isFinite })
        #expect(g.factor.count == 256)
    }
    let lbfgs = slice.withUnsafeBufferPointer {
        MLOptimizer.optimizeLPCWhitenedLBFGS(
            samples: $0, count: slice.count, initialCoeffs: initC,
            choleskyFactor: fit.factor, partWidth: 128, steps: 12
        )
    }
    #expect(!lbfgs.models.isEmpty)
    #expect(lbfgs.fisherFactor != nil)
    #expect(lbfgs.models[0].allSatisfy { $0.isFinite })

    // 3. Full ultra round-trip must remain bit-exact with MD5 verification.
    let (data, _) = FLACEncoder.encode(audio: audio, config: EncoderConfig(profile: .ultra))
    let decoded = try FLACDecoder.decode(data: data, verifyMD5: true)
    #expect(decoded.md5Verified)
    #expect(decoded.audio.channels == audio.channels)
}

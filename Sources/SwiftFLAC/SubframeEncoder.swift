import Foundation

public enum CompressionProfile: String, Sendable, CaseIterable {
    case fast
    case balanced
    case max
    case ultra
}

public struct EncoderConfig: Sendable {
    public var profile: CompressionProfile
    public var subset: Bool
    public var maxLPCOrder: Int
    public var maxPartitionOrder: Int
    public var allowEscapeCoding: Bool
    public var useVariableBlockSize: Bool
    public var fixedBlockSize: Int?
    public var gridSize: Int
    public var acceleration: AccelerationMode
    public var mlMode: MLOptimizationMode
    public var mlAdvisor: (any MLAdvisor)?

    // Enabled internally for a second fit on the winning ultra frames.
    var refineFinalModels = false
    // Enabled internally for multi-minute streams (> 500k samples) to keep full-song
    // ultra/max encodes responsive while keeping short archival clips unchanged.
    var longStreamMode = false

    public init(
        profile: CompressionProfile = .ultra,
        subset: Bool = false,
        maxLPCOrder: Int? = nil,
        maxPartitionOrder: Int? = nil,
        allowEscapeCoding: Bool = true,
        useVariableBlockSize: Bool = true,
        fixedBlockSize: Int? = nil,
        gridSize: Int? = nil,
        acceleration: AccelerationMode = .auto,
        mlMode: MLOptimizationMode = .auto,
        mlAdvisor: (any MLAdvisor)? = nil
    ) {
        self.profile = profile
        self.subset = subset
        self.allowEscapeCoding = allowEscapeCoding
        self.fixedBlockSize = fixedBlockSize
        self.useVariableBlockSize = fixedBlockSize == nil && useVariableBlockSize
        self.maxLPCOrder = maxLPCOrder ?? (subset ? 12 : (profile == .fast ? 12 : 32))
        self.maxPartitionOrder = maxPartitionOrder ?? (subset ? 8 : (profile == .fast ? 6 : 15))
        self.acceleration = acceleration
        self.mlMode = mlMode
        self.mlAdvisor = mlAdvisor
        switch profile {
        case .fast: self.gridSize = gridSize ?? 2048
        case .balanced: self.gridSize = gridSize ?? 1024
        case .max: self.gridSize = gridSize ?? 512
        case .ultra: self.gridSize = gridSize ?? 256
        }
    }

    public var effectiveMLAdvisor: (any MLAdvisor)? {
        if mlMode == .off { return nil }
        return mlAdvisor ?? AdaptiveMLAdvisor()
    }

    /// Keep automatic subset blocks within Core Audio's narrower range.
    /// The last frame can always be short, including single-frame streams.
    public var minimumBlockSize: Int { subset && fixedBlockSize == nil ? 192 : 16 }

    public func blockSizeLimit(sampleRate: Int) -> Int {
        if subset { return sampleRate <= 48_000 ? 4_608 : 16_384 }
        return 65_535
    }

    public func supports(sampleRate: Int, bitsPerSample: Int) -> Bool {
        guard (1...0xFFFFF).contains(sampleRate), (4...32).contains(bitsPerSample) else { return false }
        if !subset { return true }
        return [8, 12, 16, 20, 24, 32].contains(bitsPerSample) &&
            (sampleRate <= 65_535 || (sampleRate <= 655_350 && sampleRate % 10 == 0))
    }

    public func effectiveMaxLPCOrder(sampleRate: Int) -> Int {
        if subset && sampleRate <= 48_000 {
            return min(maxLPCOrder, 12)
        }
        return min(maxLPCOrder, 32)
    }

    public func effectiveMaxPartitionOrder() -> Int {
        subset ? min(maxPartitionOrder, 8) : min(maxPartitionOrder, 15)
    }
}

public enum SubframePayload: Sendable {
    case constant(value: Int64)
    case verbatim(samples: [Int64])
    case fixed(order: Int, warmup: [Int64], residuals: [Int32], encoding: ResidualEncoding)
    case lpc(qlp: QuantizedLPC, warmup: [Int64], residuals: [Int32], encoding: ResidualEncoding)
}

public struct EncodedSubframe: Sendable {
    public let wastedBits: Int
    public let subframeBPS: Int
    public let totalBits: Int
    public let payload: SubframePayload

    public func write(to writer: inout BitWriter) {
        // 1-bit zero pad
        writer.writeBits(0, count: 1)

        // 6-bit subframe type
        let typeCode: UInt64
        switch payload {
        case .constant:
            typeCode = 0
        case .verbatim:
            typeCode = 1
        case .fixed(let order, _, _, _):
            typeCode = UInt64(8 + order)
        case .lpc(let qlp, _, _, _):
            typeCode = UInt64(32 + qlp.order - 1)
        }
        writer.writeBits(typeCode, count: 6)

        // Wasted bits flag + unary (wastedBits - 1 zeros followed by 1).
        if wastedBits > 0 {
            writer.writeBits(1, count: 1)
            writer.writeUnary(UInt32(wastedBits - 1))
        } else {
            writer.writeBits(0, count: 1)
        }

        switch payload {
        case .constant(let value):
            writer.writeSigned(value, bits: subframeBPS)

        case .verbatim(let samples):
            for s in samples {
                writer.writeSigned(s, bits: subframeBPS)
            }

        case .fixed(let order, let warmup, let residuals, let encoding):
            for i in 0..<order {
                writer.writeSigned(warmup[i], bits: subframeBPS)
            }
            residuals.withUnsafeBufferPointer { rPtr in
                RiceCoder.write(encoding, residuals: rPtr, blocksize: residuals.count + order, predictorOrder: order, to: &writer)
            }

        case .lpc(let qlp, let warmup, let residuals, let encoding):
            let order = qlp.order
            for i in 0..<order {
                writer.writeSigned(warmup[i], bits: subframeBPS)
            }
            writer.writeBits(UInt64(qlp.precision - 1), count: 4)
            writer.writeSigned(Int64(qlp.shift), count: 5)
            for c in qlp.coeffs {
                writer.writeSigned(Int64(c), bits: qlp.precision)
            }
            residuals.withUnsafeBufferPointer { rPtr in
                RiceCoder.write(encoding, residuals: rPtr, blocksize: residuals.count + order, predictorOrder: order, to: &writer)
            }
        }
    }
}

private extension BitWriter {
    mutating func writeSigned(_ value: Int64, count: Int) {
        writeSigned(value, bits: count)
    }
}

public enum SubframeEncoder {
    /// Returns trailing zero bit count shared by all samples (0 if all zero or max `bps - 1`).
    public static func detectWastedBits(samples: UnsafeBufferPointer<Int64>, count n: Int, bps: Int) -> Int {
        var mask: UInt64 = 0
        for i in 0..<n {
            mask |= UInt64(bitPattern: samples[i])
            if (mask & 1) != 0 { return 0 }
        }
        if mask == 0 { return 0 } // Constant 0 doesn't need wasted_bits flag.
        let tz = mask.trailingZeroBitCount
        return min(tz, bps - 1)
    }

    /// Closed-form rate-distortion optimal QLP bit precision for block size `n` and
    /// linear prediction gain `G = Var(x) / Var(e)`:
    /// minimizing `order * p + (n * order * G / (24 ln 2)) * 2^(-2p)` yields
    /// `p* ≈ 0.5 * log2(n * G / 12)`.
    @inline(__always)
    private static func rateDistortionPrecision(blocksize n: Int, predictionGain gain: Double) -> Int {
        guard n > 0, gain.isFinite, gain > 0 else { return 8 }
        let p = 0.5 * log2(max(1.0, (Double(n) * gain) / 12.0))
        return max(5, min(15, Int(p.rounded())))
    }

    /// Fast exact bit-cost estimator used for fixed-block screening and variable-blocksize DP.
    /// Produces the same bit costs as `encodeFast` without allocating `EncodedSubframe` payloads,
    /// `[RicePartition]` arrays, or redundant multi-pass residual buffers.
    public static func estimateFastBits(
        samples rawSamples: UnsafeBufferPointer<Int64>,
        count n: Int,
        bps: Int,
        config: EncoderConfig,
        sampleRate: Int
    ) -> Int {
        let wasted = detectWastedBits(samples: rawSamples, count: n, bps: bps)
        let subBPS = bps - wasted
        let baseHeaderBits = 8 + (wasted > 0 ? wasted : 0)

        var wide = [Int64](repeating: 0, count: n)
        var fitsInt32 = true
        let int32Min = Int64(Int32.min)
        let int32Max = Int64(Int32.max)
        for i in 0..<n {
            let v = (wasted > 0) ? (rawSamples[i] >> wasted) : rawSamples[i]
            wide[i] = v
            if v < int32Min || v > int32Max { fitsInt32 = false }
        }

        let first = wide[0]
        var isConst = true
        for i in 1..<n {
            if wide[i] != first { isConst = false; break }
        }
        if isConst { return baseHeaderBits + subBPS }

        var bestBits = baseHeaderBits + n * subBPS
        let maxPOrder = min(config.effectiveMaxPartitionOrder(), 6)
        let allowEscape = config.allowEscapeCoding

        var residualsBuf = [Int32](repeating: 0, count: n)
        let maxFixedOrder = min(4, n - 1)
        for order in 0...maxFixedOrder {
            guard computeFixedResiduals(samples: wide, count: n, order: order, into: &residualsBuf) else { continue }
            let rCount = n - order
            let rBits = residualsBuf.withUnsafeBufferPointer {
                RiceCoder.estimateBits(
                    residuals: $0, blocksize: n, predictorOrder: order,
                    maxPartitionOrder: maxPOrder, allowEscape: allowEscape
                )
            }
            let bits = baseHeaderBits + order * subBPS + rBits
            if bits < bestBits { bestBits = bits }

            if !config.longStreamMode && (config.profile == .max || config.profile == .ultra) {
                let limit = min(config.effectiveMaxLPCOrder(sampleRate: sampleRate), n - 1)
                let last = min(limit, order + 8)
                guard last > order else { continue }
                let precision = [1, 2, 3, 3, 4][order]
                for extended in (order + 1)...last {
                    let header = baseHeaderBits + 9 + extended * (subBPS + precision)
                    if header + 10 >= bestBits { break }
                    let drop = extended - order
                    let before = RiceCoder.zigzag(residualsBuf[drop - 1])
                    let after = RiceCoder.zigzag(residualsBuf[drop])
                    guard before >= 32, before >> 3 > after else { continue }
                    let extBits = residualsBuf.withUnsafeBufferPointer { buffer in
                        RiceCoder.estimateBits(
                            residuals: UnsafeBufferPointer(rebasing: buffer[drop..<rCount]),
                            blocksize: n, predictorOrder: extended,
                            maxPartitionOrder: maxPOrder, allowEscape: allowEscape
                        )
                    }
                    let total = header + extBits
                    if total < bestBits { bestBits = total }
                }
            }
        }

        let affordableOrder = (bestBits - baseHeaderBits - 9 - 10) / (subBPS + 1)
        let maxLPC = min(config.effectiveMaxLPCOrder(sampleRate: sampleRate), n - 1, affordableOrder)
        guard maxLPC >= 1, n >= 4 else { return bestBits }

        var i32 = [Int32](repeating: 0, count: fitsInt32 ? n : 0)
        var doubleSamples = [Double](repeating: 0, count: n)
        var rawEnergy = 0.0
        for i in 0..<n {
            let v = wide[i]
            if fitsInt32 { i32[i] = Int32(v) }
            let d = Double(v)
            doubleSamples[i] = d
            rawEnergy += d * d
        }
        let rawMeanEnergy = rawEnergy / Double(n)
        guard rawMeanEnergy > 0.0 else { return bestBits }

        let quickZeroShiftTaps: [[Int32]] = [
            [1, 1, -1],
            [1, 1, 0, -1, -1, 1],
            [2, 0, -2, 1],
            [1, 1, 1, -1, -1, -1],
        ]
        for taps in quickZeroShiftTaps where taps.count <= maxLPC {
            let qlp = LPCSolver.compactQuantized(QuantizedLPC(order: taps.count, precision: 3, shift: 0, coeffs: taps))
            let ok = fitsInt32
                ? i32.withUnsafeBufferPointer { LPCSolver.computeResiduals(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
                : wide.withUnsafeBufferPointer { LPCSolver.computeResidualsWide(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
            guard ok else { continue }
            let rBits = residualsBuf.withUnsafeBufferPointer {
                RiceCoder.estimateBits(
                    residuals: $0, blocksize: n, predictorOrder: qlp.order,
                    maxPartitionOrder: maxPOrder, allowEscape: allowEscape
                )
            }
            let bits = baseHeaderBits + qlp.order * (subBPS + qlp.precision) + 9 + rBits
            if bits < bestBits { bestBits = bits }
        }

        let defaultPrecision = defaultQLPPrecision(blocksize: n, bps: subBPS, mode: .screening)
        var windowed = [Double](repeating: 0, count: n)
        var autoc = [Double](repeating: 0, count: maxLPC + 1)
        var rawCandidates: [(coeffs: [Double], precision: Int)] = []
        rawCandidates.reserveCapacity(12)

        func appendTop(_ coeffsList: [[Double]], _ errors: [Double], scale: Double, limit: Int) {
            guard !coeffsList.isEmpty else { return }
            var scored: [(idx: Int, score: Double, prec: Int)] = []
            scored.reserveCapacity(coeffsList.count)
            for idx in 0..<coeffsList.count {
                let err = max(1e-9, errors[idx] * scale)
                let gain = rawMeanEnergy / (err / Double(max(1, n)))
                let prec = config.longStreamMode
                    ? rateDistortionPrecision(blocksize: n, predictionGain: gain)
                    : min(defaultPrecision, max(6, rateDistortionPrecision(blocksize: n, predictionGain: gain) + 1))
                let score = LPCSolver.estimateSubframeBitsFromError(
                    error: err,
                    blocksize: n,
                    order: idx + 1,
                    subframeBPS: subBPS,
                    precision: prec
                )
                scored.append((idx, score, prec))
            }
            scored.sort { $0.score < $1.score }
            let take = min(limit, scored.count)
            for i in 0..<take {
                rawCandidates.append((coeffsList[scored[i].idx], scored[i].prec))
            }
        }

        doubleSamples.withUnsafeBufferPointer { sPtr in
            for window in [ApodizationWindow.hann, ApodizationWindow.tukey(0.5)] {
                let weights = window.cachedWeights(count: n)
                weights.withUnsafeBufferPointer { wPtr in
                    HardwareAccel.windowAndAutocorrelate(
                        samples: sPtr, window: wPtr, count: n, maxLag: maxLPC,
                        windowedScratch: &windowed, into: &autoc, mode: config.acceleration
                    )
                }
                guard autoc[0] > 0 else { continue }
                let (coeffsList, errors) = LPCSolver.levinsonDurbin(autoc: autoc, maxOrder: maxLPC)
                appendTop(coeffsList, errors, scale: rawMeanEnergy / autoc[0], limit: 2)
            }
        }

        if n <= 32768 && fitsInt32 {
            let fit = i32.withUnsafeBufferPointer {
                LPCSolver.covarianceFit(samples: $0, count: n, maxOrder: maxLPC, accelMode: config.acceleration)
            }
            appendTop(fit.coeffsByOrder, fit.errors, scale: 1.0, limit: 4)
            if !fit.factor.isEmpty && n >= 128 && bestBits < 7 * n {
                for ord in [6, 12, 18] where ord <= fit.coeffsByOrder.count {
                    let model = fit.coeffsByOrder[ord - 1]
                    for sh in [0, 1] {
                        guard let qlp = LPCSolver.roundWithCovariance(
                            coeffs: model, shift: sh, factor: fit.factor, beamWidth: 4
                        ) else { continue }
                        let ok = i32.withUnsafeBufferPointer {
                            LPCSolver.computeResiduals(samples: $0, count: n, qlp: qlp, into: &residualsBuf)
                        }
                        guard ok else { continue }
                        let rBits = residualsBuf.withUnsafeBufferPointer {
                            RiceCoder.estimateBits(
                                residuals: $0, blocksize: n, predictorOrder: qlp.order,
                                maxPartitionOrder: maxPOrder, allowEscape: allowEscape
                            )
                        }
                        let bits = baseHeaderBits + qlp.order * (subBPS + qlp.precision) + 9 + rBits
                        if bits < bestBits { bestBits = bits }
                    }
                }
            }
        }

        var screened: [(qlp: QuantizedLPC, screenBits: Int)] = []
        screened.reserveCapacity(rawCandidates.count)
        var seen = Set<QuantizedLPC>()
        seen.reserveCapacity(rawCandidates.count)

        for cand in rawCandidates {
            let floatCoeffs = cand.coeffs
            let precToTry = cand.precision
            guard let rawQLP = LPCSolver.quantize(coeffs: floatCoeffs, precision: precToTry) else { continue }
            let qlp = LPCSolver.compactQuantized(rawQLP)
            if qlp.coeffs.allSatisfy({ $0 == 0 }) || !seen.insert(qlp).inserted { continue }
            let ok = fitsInt32
                ? i32.withUnsafeBufferPointer { LPCSolver.computeResiduals(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
                : wide.withUnsafeBufferPointer { LPCSolver.computeResidualsWide(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
            guard ok else { continue }
            let hdr = baseHeaderBits + qlp.order * (subBPS + qlp.precision) + 9
            let rBits = residualsBuf.withUnsafeBufferPointer {
                RiceCoder.screenBits(
                    residuals: $0, blocksize: n, predictorOrder: qlp.order,
                    maxPartitionOrder: maxPOrder, allowEscape: allowEscape
                )
            }
            screened.append((qlp, hdr + rBits))
        }
        screened.sort { $0.screenBits < $1.screenBits }

        // Evaluate only top-3 unique candidates directly with single-pass exact RiceCoder.estimateBits.
        var selectedQLPs: [QuantizedLPC] = []
        selectedQLPs.reserveCapacity(3)
        var seenOrders = Set<Int>()
        for i in 0..<min(2, screened.count) {
            selectedQLPs.append(screened[i].qlp)
            seenOrders.insert(screened[i].qlp.order)
        }
        for cand in screened.dropFirst(min(2, screened.count)) {
            if selectedQLPs.count >= 3 { break }
            if seenOrders.insert(cand.qlp.order).inserted { selectedQLPs.append(cand.qlp) }
        }
        for cand in screened.dropFirst(min(2, screened.count)) where selectedQLPs.count < 3 {
            if !selectedQLPs.contains(cand.qlp) { selectedQLPs.append(cand.qlp) }
        }

        for qlp in selectedQLPs {
            let ok = fitsInt32
                ? i32.withUnsafeBufferPointer { LPCSolver.computeResiduals(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
                : wide.withUnsafeBufferPointer { LPCSolver.computeResidualsWide(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
            guard ok else { continue }
            let rBits = residualsBuf.withUnsafeBufferPointer {
                RiceCoder.estimateBits(
                    residuals: $0, blocksize: n, predictorOrder: qlp.order,
                    maxPartitionOrder: maxPOrder, allowEscape: allowEscape
                )
            }
            let bits = baseHeaderBits + qlp.order * (subBPS + qlp.precision) + 9 + rBits
            if bits < bestBits { bestBits = bits }
        }
        return bestBits
    }

    public static func encodeFast(
        samples: UnsafeBufferPointer<Int64>,
        count n: Int,
        bps: Int,
        config: EncoderConfig,
        sampleRate: Int
    ) -> EncodedSubframe {
        encode(
            samples: samples,
            count: n,
            bps: bps,
            config: config,
            sampleRate: sampleRate,
            mode: .screening
        )
    }

    public static func encodeOptimal(
        samples: UnsafeBufferPointer<Int64>,
        count n: Int,
        bps: Int,
        config: EncoderConfig,
        sampleRate: Int
    ) -> EncodedSubframe {
        let mode: SearchMode
        switch config.profile {
        case .fast: mode = .screening
        case .balanced: mode = .balanced
        case .max: mode = .max
        case .ultra: mode = .ultra
        }
        let result = encode(
            samples: samples,
            count: n,
            bps: bps,
            config: config,
            sampleRate: sampleRate,
            mode: mode
        )
        // On long blocks, accumulation order can change a close model
        // ranking. A wider beam can also displace an earlier refinement
        // seed. Preserve the standard scalar fit as an independent option
        // while scoring its quantized predictors on the selected backend.
        guard config.refineFinalModels, n >= 16_384, HardwareAccel.usesAccelerate(config.acceleration)
        else { return result }
        var standard = config
        standard.refineFinalModels = false
        let alternate = encode(samples: samples, count: n, bps: bps, config: standard,
                               sampleRate: sampleRate, mode: mode, scalarFit: true)
        return alternate.totalBits < result.totalBits ? alternate : result
    }

    private enum SearchMode {
        case screening
        case balanced
        case max
        case ultra
    }

    // The same finite difference can be represented by an LPC with extra
    // zero coefficients. A larger warm-up then bypasses initial outliers.
    private static let fixedTaps: [[Int32]] = [
        [], [1], [2, -1], [3, -3, 1], [4, -6, 4, -1]
    ]

    private static func encode(
        samples rawSamples: UnsafeBufferPointer<Int64>,
        count n: Int,
        bps: Int,
        config: EncoderConfig,
        sampleRate: Int,
        mode: SearchMode,
        scalarFit: Bool = false
    ) -> EncodedSubframe {
        // Different summation orders can move a continuous model across
        // a rounding boundary. Fit the finalists again with scalar sums,
        // still using the selected GPU/CPU backend for exact bit scoring.
        let fittingMode: AccelerationMode = scalarFit || config.refineFinalModels ? .cpu : config.acceleration
        // 1. Strip wasted trailing zero bits.
        let wasted = detectWastedBits(samples: rawSamples, count: n, bps: bps)
        let subBPS = bps - wasted
        let wastedHeaderBits = wasted > 0 ? wasted : 0
        let baseHeaderBits = 8 + wastedHeaderBits

        var wide = [Int64](repeating: 0, count: n)
        var fitsInt32 = true
        let int32Min = Int64(Int32.min)
        let int32Max = Int64(Int32.max)
        for i in 0..<n {
            let v = (wasted > 0) ? (rawSamples[i] >> wasted) : rawSamples[i]
            wide[i] = v
            if v < int32Min || v > int32Max {
                fitsInt32 = false
            }
        }

        // 2. Check CONSTANT subframe.
        let first = wide[0]
        var isConst = true
        for i in 1..<n {
            if wide[i] != first {
                isConst = false
                break
            }
        }
        if isConst {
            return EncodedSubframe(
                wastedBits: wasted,
                subframeBPS: subBPS,
                totalBits: baseHeaderBits + subBPS,
                payload: .constant(value: first)
            )
        }

        // 3. Baseline: VERBATIM subframe.
        var best = EncodedSubframe(
            wastedBits: wasted,
            subframeBPS: subBPS,
            totalBits: baseHeaderBits + n * subBPS,
            payload: .verbatim(samples: wide)
        )

        let maxPOrder = (mode == .screening) ? min(config.effectiveMaxPartitionOrder(), 6) : config.effectiveMaxPartitionOrder()
        let allowEscape = config.allowEscapeCoding
        let exactAllK = (mode == .max || mode == .ultra)

        // 4. Evaluate all FIXED predictors (orders 0..4).
        let maxFixedOrder = min(4, n - 1)
        var residualsBuf = [Int32](repeating: 0, count: n)
        for order in 0...maxFixedOrder {
            guard computeFixedResiduals(samples: wide, count: n, order: order, into: &residualsBuf) else {
                continue
            }
            let rCount = n - order
            let enc = residualsBuf.withUnsafeBufferPointer { rPtr in
                RiceCoder.optimize(
                    residuals: rPtr,
                    blocksize: n,
                    predictorOrder: order,
                    maxPartitionOrder: maxPOrder,
                    allowEscape: allowEscape,
                    exactAllK: exactAllK
                )
            }
            let bits = baseHeaderBits + order * subBPS + enc.totalBits
            if bits < best.totalBits {
                let warmup = Array(wide[0..<order])
                let rCopy = Array(residualsBuf[0..<rCount])
                best = EncodedSubframe(
                    wastedBits: wasted,
                    subframeBPS: subBPS,
                    totalBits: bits,
                    payload: .fixed(order: order, warmup: warmup, residuals: rCopy, encoding: enc)
                )
            }

            // Extending the warm-up leaves all subsequent predictions
            // unchanged. Price only the suffix, including its new partition
            // boundaries, then copy samples just for a winning alternative.
            if mode == .max || mode == .ultra {
                let limit = min(config.effectiveMaxLPCOrder(sampleRate: sampleRate), n - 1)
                let last = mode == .ultra ? limit : min(limit, order + 8)
                guard last > order else { continue }
                let precision = [1, 2, 3, 3, 4][order]
                for extended in (order + 1)...last {
                    let header = baseHeaderBits + 9 + extended * (subBPS + precision)
                    if header + 10 >= best.totalBits { break }
                    let drop = extended - order
                    // Skip unremarkable residuals. Large initial errors or a
                    // transition to exact prediction justify extra warm-up PCM.
                    let before = RiceCoder.zigzag(residualsBuf[drop - 1])
                    let after = RiceCoder.zigzag(residualsBuf[drop])
                    guard before >= 32, before >> 3 > after else { continue }
                    let candidate = residualsBuf.withUnsafeBufferPointer { buffer in
                        RiceCoder.optimize(residuals: UnsafeBufferPointer(rebasing: buffer[drop..<rCount]),
                            blocksize: n, predictorOrder: extended, maxPartitionOrder: maxPOrder,
                            allowEscape: allowEscape)
                    }
                    let total = header + candidate.totalBits
                    guard total < best.totalBits else { continue }
                    let taps = fixedTaps[order] + [Int32](repeating: 0, count: drop)
                    let qlp = QuantizedLPC(order: extended, precision: precision, shift: 0, coeffs: taps)
                    best = EncodedSubframe(wastedBits: wasted, subframeBPS: subBPS, totalBits: total,
                        payload: .lpc(qlp: qlp, warmup: Array(wide.prefix(extended)),
                                      residuals: Array(residualsBuf[drop..<rCount]), encoding: candidate))
                }
            }
        }

        // 5. Evaluate LPC predictors (orders 1...maxLPC).
        // Even a perfect LPC fit pays for warm-up PCM and at least one bit per tap.
        let affordableOrder = (best.totalBits - baseHeaderBits - 9 - 10) / (subBPS + 1)
        let maxLPC = min(config.effectiveMaxLPCOrder(sampleRate: sampleRate), n - 1, affordableOrder)
        guard maxLPC >= 1, n >= 4 else { return best }

        // Create Int32 mirror when samples fit (fast path for 8/16/24-bit and normal 32-bit),
        // and Double mirror once for feature extraction and hardware-accelerated windowing.
        var i32 = [Int32](repeating: 0, count: fitsInt32 ? n : 0)
        var doubleSamples = [Double](repeating: 0, count: n)
        var rawEnergy = 0.0
        for i in 0..<n {
            let v = wide[i]
            if fitsInt32 { i32[i] = Int32(v) }
            let d = Double(v)
            doubleSamples[i] = d
            rawEnergy += d * d
        }
        let rawMeanEnergy = rawEnergy / Double(n)
        guard rawMeanEnergy > 0.0 else { return best }

        // Evaluate ultra-cheap exact zero-shift integer predictors right away (including during
        // DP screening!) so quiet/smooth regions avoid right-shift truncation bias.
        let quickZeroShiftTaps: [[Int32]] = [
            [1, 1, -1],
            [1, 1, 0, -1, -1, 1],
            [2, 0, -2, 1],
            [1, 1, 1, -1, -1, -1],
        ]
        for taps in quickZeroShiftTaps where taps.count <= maxLPC {
            let qlp = LPCSolver.compactQuantized(
                QuantizedLPC(order: taps.count, precision: 3, shift: 0, coeffs: taps)
            )
            let ok: Bool
            if fitsInt32 {
                ok = i32.withUnsafeBufferPointer { LPCSolver.computeResiduals(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
            } else {
                ok = wide.withUnsafeBufferPointer { LPCSolver.computeResidualsWide(samples: $0, count: n, qlp: qlp, into: &residualsBuf) }
            }
            guard ok else { continue }
            let enc = residualsBuf.withUnsafeBufferPointer { rPtr in
                RiceCoder.optimize(
                    residuals: rPtr,
                    blocksize: n,
                    predictorOrder: qlp.order,
                    maxPartitionOrder: maxPOrder,
                    allowEscape: allowEscape,
                    exactAllK: exactAllK
                )
            }
            let bits = baseHeaderBits + qlp.order * (subBPS + qlp.precision) + 9 + enc.totalBits
            if bits < best.totalBits {
                let warmup = Array(wide[0..<qlp.order])
                let rCopy = Array(residualsBuf[0..<(n - qlp.order)])
                best = EncodedSubframe(
                    wastedBits: wasted,
                    subframeBPS: subBPS,
                    totalBits: bits,
                    payload: .lpc(qlp: qlp, warmup: warmup, residuals: rCopy, encoding: enc)
                )
            }
        }

        // Consult ML advisor on non-screening passes to steer zero-shift, gradient optimization, and noise pruning.
        let advice: SubframeAdvice
        if mode != .screening, let advisor = config.effectiveMLAdvisor {
            let feats = SubframeFeatures.extract(samples: doubleSamples, bps: subBPS)
            advice = advisor.adviseSubframe(features: feats, maxLPCOrder: maxLPC, profile: config.profile)
            if advice.skipDeepLPC {
                // Verify quickly with order-1..2 covariance before skipping deep search on white noise.
                if fitsInt32 && n >= 16 {
                    let quickFit = i32.withUnsafeBufferPointer {
                        LPCSolver.covarianceFit(samples: $0, count: n, maxOrder: min(4, maxLPC), accelMode: fittingMode)
                    }
                    for model in quickFit.coeffsByOrder {
                        guard let rawQ = LPCSolver.quantize(coeffs: model, precision: 8) else { continue }
                        let qlp = LPCSolver.compactQuantized(rawQ)
                        let ok = i32.withUnsafeBufferPointer {
                            LPCSolver.computeResiduals(samples: $0, count: n, qlp: qlp, into: &residualsBuf)
                        }
                        guard ok else { continue }
                        let enc = residualsBuf.withUnsafeBufferPointer {
                            RiceCoder.optimize(residuals: $0, blocksize: n, predictorOrder: qlp.order,
                                               maxPartitionOrder: maxPOrder, allowEscape: allowEscape)
                        }
                        let bits = baseHeaderBits + qlp.order * (subBPS + qlp.precision) + 9 + enc.totalBits
                        if bits < best.totalBits {
                            best = EncodedSubframe(
                                wastedBits: wasted, subframeBPS: subBPS, totalBits: bits,
                                payload: .lpc(qlp: qlp, warmup: Array(wide[0..<qlp.order]),
                                              residuals: Array(residualsBuf[0..<(n - qlp.order)]), encoding: enc)
                            )
                        }
                    }
                }
                return best
            }
        } else {
            advice = SubframeAdvice(
                prioritizeZeroShift: false,
                enableGradientRiceOptimization: (config.mlMode == .optimize || (config.mlMode == .auto && (mode == .max || mode == .ultra))),
                skipDeepLPC: false,
                preferredOrders: [],
                gradientSteps: (mode == .ultra ? 24 : 18)
            )
        }

        let windows: [ApodizationWindow]
        let defaultPrecision = defaultQLPPrecision(blocksize: n, bps: subBPS, mode: mode)
        let perWindowOrders: Int
        let topKToEvaluate: Int
        let precisionRange: [Int]
        let tryBothRounding: Bool
        let tryShiftBias: Bool
        let tryBurg: Bool
        let tryCovariance: Bool
        let irlsIterations: Int
        let irlsTopK: Int
        let coordDescentPasses: Int
        let coordDescentTopK: Int

        switch mode {
        case .screening:
            windows = [.hann, .tukey(0.5)]
            perWindowOrders = 2
            topKToEvaluate = 3
            precisionRange = [defaultPrecision]
            tryBothRounding = false
            tryShiftBias = false
            tryBurg = false
            tryCovariance = (n <= 32768)
            irlsIterations = 0
            irlsTopK = 0
            coordDescentPasses = 0
            coordDescentTopK = 0
        case .balanced:
            windows = ApodizationWindow.balancedSet()
            perWindowOrders = 2
            topKToEvaluate = 8
            precisionRange = Array(max(5, defaultPrecision - 2)...15)
            tryBothRounding = false
            tryShiftBias = false
            tryBurg = true
            tryCovariance = true
            irlsIterations = 4
            irlsTopK = 1
            coordDescentPasses = 1
            coordDescentTopK = 1
        case .max:
            if config.longStreamMode {
                windows = ApodizationWindow.balancedSet()
                perWindowOrders = 2
                topKToEvaluate = 6
                precisionRange = Array(max(8, defaultPrecision - 1)...15)
                tryBothRounding = false
                tryShiftBias = false
                tryBurg = true
                tryCovariance = true
                irlsIterations = 3
                irlsTopK = 1
                coordDescentPasses = 1
                coordDescentTopK = 1
            } else {
                windows = ApodizationWindow.maxSet(blocksize: n)
                perWindowOrders = 3
                topKToEvaluate = 12
                precisionRange = Array(max(5, defaultPrecision - 3)...15)
                tryBothRounding = true
                tryShiftBias = true
                tryBurg = true
                tryCovariance = true
                irlsIterations = 6
                irlsTopK = 2
                coordDescentPasses = 2
                coordDescentTopK = 2
            }
        case .ultra:
            if config.longStreamMode {
                windows = ApodizationWindow.longUltraSet(blocksize: n)
                perWindowOrders = 3
                topKToEvaluate = 14
                precisionRange = Array(3...15) // trimmed dynamically around SNR-optimal p* below
                tryBothRounding = true
                tryShiftBias = true
                tryBurg = true
                tryCovariance = true
                irlsIterations = 6
                irlsTopK = 3
                coordDescentPasses = 2
                coordDescentTopK = 2
            } else {
                windows = ApodizationWindow.maxSet(blocksize: n)
                perWindowOrders = 4
                topKToEvaluate = 18
                precisionRange = (n <= 1024) ? Array(3...15) : Array(max(4, defaultPrecision - 4)...15)
                tryBothRounding = true
                tryShiftBias = true
                tryBurg = true
                tryCovariance = true
                irlsIterations = 7
                irlsTopK = config.refineFinalModels ? 5 : 3
                coordDescentPasses = 4
                coordDescentTopK = 3
            }
        }

        // Collect unbiased candidate LPC models: pick top `perWindowOrders` INSIDE each window
        // (avoiding cross-window energy bias), plus top orders from Burg and fast O(n*p) Covariance.
        var windowed = [Double](repeating: 0, count: n)
        var autoc = [Double](repeating: 0, count: maxLPC + 1)
        var rawCandidates: [(coeffs: [Double], optPrec: Int)] = []
        rawCandidates.reserveCapacity(windows.count * perWindowOrders + 20)
        var bestEstimatedPrec = defaultPrecision
        var bestEstimatedScore = Double.infinity

        func appendTopOrders(coeffsList: [[Double]], errors: [Double], scale: Double, count limit: Int) {
            guard !coeffsList.isEmpty else { return }
            var scored: [(idx: Int, score: Double, prec: Int)] = []
            scored.reserveCapacity(coeffsList.count)
            for idx in 0..<coeffsList.count {
                let order = idx + 1
                let err = max(1e-9, errors[idx] * scale)
                let gain = rawMeanEnergy / (err / Double(max(1, n)))
                let rdPrec = rateDistortionPrecision(blocksize: n, predictionGain: gain)
                // Use rate-distortion optimal precision so high-order models on 16-bit audio
                // aren't artificially handicapped by 14-bit header assumptions.
                let effPrec = (mode == .screening) ? defaultPrecision : rdPrec
                let score = LPCSolver.estimateSubframeBitsFromError(
                    error: err,
                    blocksize: n,
                    order: order,
                    subframeBPS: subBPS,
                    precision: effPrec
                )
                scored.append((idx, score, rdPrec))
            }
            scored.sort { $0.score < $1.score }
            if let top = scored.first, top.score < bestEstimatedScore {
                bestEstimatedScore = top.score
                bestEstimatedPrec = top.prec
            }
            let take = min(limit, scored.count)
            var included = Set<Int>()
            for i in 0..<take {
                let idx = scored[i].idx
                included.insert(idx)
                rawCandidates.append((coeffsList[idx], scored[i].prec))
            }
            // Include the highest order in max/ultra and any ML-advised preferred orders.
            if (mode == .max || mode == .ultra) && coeffsList.count >= 16 {
                let hi = coeffsList.count - 1
                if included.insert(hi).inserted {
                    let err = max(1e-9, errors[hi] * scale)
                    let gain = rawMeanEnergy / (err / Double(max(1, n)))
                    rawCandidates.append((coeffsList[hi], rateDistortionPrecision(blocksize: n, predictionGain: gain)))
                }
            }
            for pref in advice.preferredOrders {
                let idx = pref - 1
                if idx >= 0 && idx < coeffsList.count && included.insert(idx).inserted {
                    let err = max(1e-9, errors[idx] * scale)
                    let gain = rawMeanEnergy / (err / Double(max(1, n)))
                    rawCandidates.append((coeffsList[idx], rateDistortionPrecision(blocksize: n, predictionGain: gain)))
                }
            }
        }

        doubleSamples.withUnsafeBufferPointer { sPtr in
            for window in windows {
                let weights = window.cachedWeights(count: n)
                weights.withUnsafeBufferPointer { wPtr in
                    HardwareAccel.windowAndAutocorrelate(
                        samples: sPtr,
                        window: wPtr,
                        count: n,
                        maxLag: maxLPC,
                        windowedScratch: &windowed,
                        into: &autoc,
                        mode: fittingMode
                    )
                }
                guard autoc[0] > 0 else { continue }
                // Normalize error by `rawMeanEnergy / autoc[0]` so every window predicts on true signal scale.
                let scale = rawMeanEnergy / autoc[0]
                let (coeffsList, errors) = LPCSolver.levinsonDurbin(autoc: autoc, maxOrder: maxLPC)
                appendTopOrders(coeffsList: coeffsList, errors: errors, scale: scale, count: perWindowOrders)
            }
        }

        if tryBurg && fitsInt32 {
            let (burgCoeffs, burgErrors) = i32.withUnsafeBufferPointer {
                LPCSolver.burg(samples: $0, count: n, maxOrder: maxLPC)
            }
            appendTopOrders(coeffsList: burgCoeffs, errors: burgErrors, scale: 1.0, count: perWindowOrders + 2)
        }

        var covarianceFactor = [Double]()
        var covarianceModels = [[Double]]()
        var covarianceMatrixA = [Double]()
        var covarianceRHSB = [Double]()
        if tryCovariance && fitsInt32 {
            let fit = i32.withUnsafeBufferPointer {
                LPCSolver.covarianceFit(samples: $0, count: n, maxOrder: maxLPC, accelMode: fittingMode)
            }
            covarianceFactor = fit.factor
            covarianceModels = fit.coeffsByOrder
            covarianceMatrixA = fit.matrixA
            covarianceRHSB = fit.rhsB
            appendTopOrders(coeffsList: fit.coeffsByOrder, errors: fit.errors, scale: 1.0, count: perWindowOrders + 2)

            // During DP screening (`mode == .screening`), also probe fast low-shift (shift = 0, 1)
            // lattice predictors so the DP accurately sees half-integer / integer low-bias regimes!
            if mode == .screening && !covarianceFactor.isEmpty && n >= 128 && best.totalBits < 7 * n {
                let probeOrders = [6, 12, 18].filter { $0 <= covarianceModels.count }
                for ord in probeOrders {
                    let model = covarianceModels[ord - 1]
                    for sh in [0, 1] {
                        guard let qlp = LPCSolver.roundWithCovariance(
                            coeffs: model, shift: sh, factor: covarianceFactor, beamWidth: 4
                        ) else { continue }
                        let ok = i32.withUnsafeBufferPointer {
                            LPCSolver.computeResiduals(samples: $0, count: n, qlp: qlp, into: &residualsBuf)
                        }
                        guard ok else { continue }
                        let enc = residualsBuf.withUnsafeBufferPointer {
                            RiceCoder.optimize(residuals: $0, blocksize: n, predictorOrder: qlp.order,
                                               maxPartitionOrder: maxPOrder, allowEscape: allowEscape)
                        }
                        let bits = baseHeaderBits + qlp.order * (subBPS + qlp.precision) + 9 + enc.totalBits
                        if bits < best.totalBits {
                            best = EncodedSubframe(
                                wastedBits: wasted, subframeBPS: subBPS, totalBits: bits,
                                payload: .lpc(qlp: qlp, warmup: Array(wide[0..<qlp.order]),
                                              residuals: Array(residualsBuf[0..<(n - qlp.order)]), encoding: enc)
                            )
                        }
                    }
                }
            }
        }

        // Screen ALL collected models on ACTUAL unwindowed quantized residuals using fast Rice screening!
        // This guarantees windows, Burg, and Covariance compete strictly on real unwindowed bits.
        struct ScreenedCandidate {
            let coeffs: [Double]
            let screenBits: Int
        }
        var screened: [ScreenedCandidate] = []
        screened.reserveCapacity(rawCandidates.count)
        var seenQLPSigs = Set<QuantizedLPC>()
        seenQLPSigs.reserveCapacity(rawCandidates.count)

        for cand in rawCandidates {
            let floatCoeffs = cand.coeffs
            let order = floatCoeffs.count
            let screenPrec = (mode == .screening) ? defaultPrecision : cand.optPrec
            guard let rawQLP = LPCSolver.quantize(coeffs: floatCoeffs, precision: screenPrec) else { continue }
            let qlp = LPCSolver.compactQuantized(rawQLP)
            if qlp.coeffs.allSatisfy({ $0 == 0 }) { continue }
            guard seenQLPSigs.insert(qlp).inserted else { continue }

            let ok: Bool
            if fitsInt32 {
                ok = i32.withUnsafeBufferPointer { sPtr in
                    LPCSolver.computeResiduals(samples: sPtr, count: n, qlp: qlp, into: &residualsBuf)
                }
            } else {
                ok = wide.withUnsafeBufferPointer { sPtr in
                    LPCSolver.computeResidualsWide(samples: sPtr, count: n, qlp: qlp, into: &residualsBuf)
                }
            }
            guard ok else { continue }
            let headerBits = baseHeaderBits + order * (subBPS + qlp.precision) + 9
            let resBits = residualsBuf.withUnsafeBufferPointer { rPtr in
                RiceCoder.screenBits(
                    residuals: rPtr,
                    blocksize: n,
                    predictorOrder: order,
                    maxPartitionOrder: maxPOrder,
                    allowEscape: allowEscape
                )
            }
            screened.append(ScreenedCandidate(coeffs: floatCoeffs, screenBits: headerBits + resBits))
        }

        screened.sort { $0.screenBits < $1.screenBits }

        // Select top finalists: preserve best overall plus best per distinct order.
        var selectedCoeffs: [[Double]] = []
        selectedCoeffs.reserveCapacity(topKToEvaluate + 4)
        var seenOrders = Set<Int>()
        let topDirect = min(mode == .screening ? 2 : 4, screened.count)
        for i in 0..<topDirect {
            selectedCoeffs.append(screened[i].coeffs)
            seenOrders.insert(screened[i].coeffs.count)
        }
        for cand in screened.dropFirst(topDirect) {
            if selectedCoeffs.count >= topKToEvaluate { break }
            if seenOrders.insert(cand.coeffs.count).inserted {
                selectedCoeffs.append(cand.coeffs)
            }
        }
        for cand in screened.dropFirst(topDirect) where selectedCoeffs.count < topKToEvaluate {
            selectedCoeffs.append(cand.coeffs)
        }

        // Track best quantized LPC solution per order so IRLS, ML gradient optimization, lattice
        // rounding, and coordinate descent refine top distinct orders.
        struct ScoredQLP {
            let qlp: QuantizedLPC
            let floatCoeffs: [Double]
            let partitionOrder: Int
            let totalBits: Int
        }
        struct FisherSystem {
            let factor: [Double]
            let matrixA: [Double]
            let rhsB: [Double]
            var models: [[Double]]
        }
        var bestByOrderFinal = [Int: ScoredQLP]()
        var fisherSystemByOrder = [Int: FisherSystem]()

        func rankedModels() -> [ScoredQLP] {
            bestByOrderFinal.values.sorted { ($0.totalBits, $0.qlp.order) < ($1.totalBits, $1.qlp.order) }
        }

        func recordWinner(_ winner: LPCEvalResult, floatCoeffs: [Double]) {
            let order = winner.qlp.order
            if winner.totalBits < (bestByOrderFinal[order]?.totalBits ?? Int.max) {
                bestByOrderFinal[order] = ScoredQLP(
                    qlp: winner.qlp,
                    floatCoeffs: floatCoeffs,
                    partitionOrder: winner.encoding.partitionOrder,
                    totalBits: winner.totalBits
                )
            }
            if winner.totalBits < best.totalBits {
                let warmup = Array(wide[0..<order])
                best = EncodedSubframe(
                    wastedBits: wasted,
                    subframeBPS: subBPS,
                    totalBits: winner.totalBits,
                    payload: .lpc(qlp: winner.qlp, warmup: warmup, residuals: winner.residuals, encoding: winner.encoding)
                )
            }
        }

        var evaluated = Set<QuantizedLPC>()
        let evalMaxPOrder = min(maxPOrder, mode == .screening ? 6 : 12)

        /// Batch-evaluates candidate `(qlp, floatCoeffs)` items using Metal GPU (when eligible) or SIMD CPU,
        /// then materializes full `ResidualEncoding` only for the per-order winners that improve best-so-far.
        func evaluateQLPCandidateBatch(_ items: [(qlp: QuantizedLPC, floatCoeffs: [Double])]) {
            guard !items.isEmpty else { return }
            if fitsInt32 {
                let batchCands = items.map { item -> BatchQLPCandidate in
                    let hdr = baseHeaderBits + item.qlp.order * (subBPS + item.qlp.precision) + 9
                    return BatchQLPCandidate(qlp: item.qlp, headerBits: hdr)
                }
                let evalResults = HardwareAccel.evaluateQLPBatch(
                    samples: i32,
                    candidates: batchCands,
                    maxPartitionOrder: evalMaxPOrder,
                    allowEscape: allowEscape,
                    mode: config.acceleration
                )
                // Track best candidate per order from this batch.
                var bestIdxByOrder = [Int: (idx: Int, bits: Int)]()
                for idx in 0..<items.count {
                    let res = evalResults[idx]
                    guard res.valid else { continue }
                    let ord = items[idx].qlp.order
                    if res.totalBits < (bestIdxByOrder[ord]?.bits ?? Int.max) {
                        bestIdxByOrder[ord] = (idx, res.totalBits)
                    }
                }
                for (ord, hit) in bestIdxByOrder.sorted(by: { $0.key < $1.key }) {
                    // Only materialize full partition array if this can beat the order's best or global best.
                    let curOrderBest = bestByOrderFinal[ord]?.totalBits ?? Int.max
                    if hit.bits >= curOrderBest && hit.bits >= best.totalBits { continue }
                    let winnerQLP = items[hit.idx].qlp
                    let ok = i32.withUnsafeBufferPointer {
                        LPCSolver.computeResiduals(samples: $0, count: n, qlp: winnerQLP, into: &residualsBuf)
                    }
                    guard ok else { continue }
                    let enc = residualsBuf.withUnsafeBufferPointer {
                        RiceCoder.optimize(
                            residuals: $0,
                            blocksize: n,
                            predictorOrder: ord,
                            maxPartitionOrder: maxPOrder,
                            allowEscape: allowEscape,
                            exactAllK: true
                        )
                    }
                    let total = baseHeaderBits + ord * (subBPS + winnerQLP.precision) + 9 + enc.totalBits
                    recordWinner(
                        LPCEvalResult(qlp: winnerQLP, residuals: Array(residualsBuf[0..<(n - ord)]),
                                      encoding: enc, totalBits: total),
                        floatCoeffs: items[hit.idx].floatCoeffs
                    )
                }
            } else {
                // Wide (Int64) fallback for 32-bit stereo side channels.
                var bestByOrd = [Int: (qlp: QuantizedLPC, floatCoeffs: [Double], bits: Int)]()
                for item in items {
                    let ord = item.qlp.order
                    let ok = wide.withUnsafeBufferPointer {
                        LPCSolver.computeResidualsWide(samples: $0, count: n, qlp: item.qlp, into: &residualsBuf)
                    }
                    guard ok else { continue }
                    let rBits = residualsBuf.withUnsafeBufferPointer {
                        RiceCoder.estimateBits(
                            residuals: $0, blocksize: n, predictorOrder: ord,
                            maxPartitionOrder: evalMaxPOrder, allowEscape: allowEscape
                        )
                    }
                    let total = baseHeaderBits + ord * (subBPS + item.qlp.precision) + 9 + rBits
                    if total < (bestByOrd[ord]?.bits ?? Int.max) {
                        bestByOrd[ord] = (item.qlp, item.floatCoeffs, total)
                    }
                }
                for (ord, hit) in bestByOrd.sorted(by: { $0.key < $1.key }) {
                    let ok = wide.withUnsafeBufferPointer {
                        LPCSolver.computeResidualsWide(samples: $0, count: n, qlp: hit.qlp, into: &residualsBuf)
                    }
                    guard ok else { continue }
                    let enc = residualsBuf.withUnsafeBufferPointer {
                        RiceCoder.optimize(residuals: $0, blocksize: n, predictorOrder: ord,
                                           maxPartitionOrder: maxPOrder, allowEscape: allowEscape, exactAllK: true)
                    }
                    let total = baseHeaderBits + ord * (subBPS + hit.qlp.precision) + 9 + enc.totalBits
                    recordWinner(
                        LPCEvalResult(qlp: hit.qlp, residuals: Array(residualsBuf[0..<(n - ord)]),
                                      encoding: enc, totalBits: total),
                        floatCoeffs: hit.floatCoeffs
                    )
                }
            }
        }

        func expandQuantizedCandidates(
            models: [[Double]],
            precisions: [Int],
            bothRounding: Bool,
            shiftBias: Bool
        ) -> [(qlp: QuantizedLPC, floatCoeffs: [Double])] {
            var batch: [(qlp: QuantizedLPC, floatCoeffs: [Double])] = []
            let roundingModes: [Bool] = bothRounding ? [true, false] : [true]
            let shiftBiases: [Int] = shiftBias ? [0, -1, 1] : [0]
            for floatCoeffs in models {
                for prec in precisions {
                    for ef in roundingModes {
                        for sb in shiftBiases {
                            guard let rawQLP = LPCSolver.quantize(
                                coeffs: floatCoeffs,
                                precision: prec,
                                errorFeedback: ef,
                                shiftBias: sb
                            ) else { continue }
                            let qlp = LPCSolver.compactQuantized(rawQLP)
                            if qlp.coeffs.allSatisfy({ $0 == 0 }) || !evaluated.insert(qlp).inserted { continue }
                            batch.append((qlp, floatCoeffs))
                        }
                    }
                }
            }
            return batch
        }

        // Center precision search dynamically around the signal's rate-distortion optimal precision p*.
        // On 16-bit music p* is typically 5..9 (saving 150+ header bits/subframe); on quiet/short
        // frames precision 3..4 can win; on 24-bit clean signals p* is 13..15.
        let effectivePrecisionRange: [Int]
        switch mode {
        case .screening:
            effectivePrecisionRange = [defaultPrecision]
        case .balanced:
            let lo = max(4, min(bestEstimatedPrec - 1, defaultPrecision - 2))
            let hi = min(15, max(bestEstimatedPrec + 3, defaultPrecision))
            effectivePrecisionRange = Array(lo...hi)
        case .max:
            let lo = max(3, min(bestEstimatedPrec - 2, defaultPrecision - 3))
            let hi = config.longStreamMode ? min(15, bestEstimatedPrec + 3) : 15
            effectivePrecisionRange = Array(lo...max(lo, hi))
        case .ultra:
            if config.longStreamMode {
                let lo = max(3, bestEstimatedPrec - 2)
                let hi = min(15, bestEstimatedPrec + 3)
                effectivePrecisionRange = Array(lo...max(lo, hi))
            } else {
                let lo = max(3, min(bestEstimatedPrec - 2, precisionRange.first ?? 5))
                effectivePrecisionRange = Array(lo...15)
            }
        }

        // Batch-evaluate all selected finalist models across precisions/roundings/shift-biases!
        let initialBatch = expandQuantizedCandidates(
            models: selectedCoeffs,
            precisions: effectivePrecisionRange,
            bothRounding: tryBothRounding,
            shiftBias: tryShiftBias
        )
        evaluateQLPCandidateBatch(initialBatch)

        // 6. Exact FLAC partition-aware AMX-accelerated Rice-EM IRLS, Geometric-Mean fine-partition
        //    IRLS, Cholesky-whitened Quasi-Newton L-BFGS, and Adam Rice-entropy optimization!
        if irlsIterations > 0 && fitsInt32 {
            let topSeeds = rankedModels().prefix(irlsTopK)
            var refinedBatch: [(qlp: QuantizedLPC, floatCoeffs: [Double])] = []
            let runMLGrad = (config.mlMode == .optimize || (config.mlMode == .auto && (mode == .max || mode == .ultra)))
                && advice.enableGradientRiceOptimization && advice.gradientSteps > 0

            i32.withUnsafeBufferPointer { sPtr in
                for (seedIdx, seed) in topSeeds.enumerated() {
                    let order = seed.qlp.order
                    let irlsOut = LPCSolver.irlsWithFactor(
                        samples: sPtr,
                        count: n,
                        initialCoeffs: seed.floatCoeffs,
                        iterations: irlsIterations,
                        partitionOrder: seed.partitionOrder,
                        maxPartitionOrder: maxPOrder,
                        allowEscape: allowEscape,
                        accelMode: fittingMode
                    )
                    var allRefined = irlsOut.models
                    var fisherModels: [[Double]] = []
                    if let lastIRLS = irlsOut.models.last { fisherModels.append(lastIRLS) }
                    if let wf = irlsOut.weightedFactor {
                        fisherSystemByOrder[order] = FisherSystem(
                            factor: wf, matrixA: irlsOut.matrixA, rhsB: irlsOut.rhsB, models: fisherModels
                        )
                    }

                    // Geometric-Mean 128-sample partition IRLS on top seed (directly targets deep Rice partitioning!).
                    if (mode == .max || mode == .ultra) && seedIdx == 0 && n >= 256 && order >= 4 {
                        if let geo = LPCSolver.geometricMeanIRLS(
                            samples: sPtr,
                            count: n,
                            initialCoeffs: seed.floatCoeffs,
                            partWidth: 128,
                            iterations: config.longStreamMode ? 5 : 6,
                            accelMode: fittingMode
                        ) {
                            allRefined.append(geo.coeffs)
                            if var sys = fisherSystemByOrder[order] {
                                sys.models.append(geo.coeffs)
                                fisherSystemByOrder[order] = sys
                            } else {
                                fisherSystemByOrder[order] = FisherSystem(
                                    factor: geo.factor, matrixA: geo.matrixA, rhsB: geo.rhsB, models: [geo.coeffs]
                                )
                            }
                        }
                    }

                    let runGradForSeed = runMLGrad && (!config.longStreamMode || seedIdx == 0)
                    let gradSteps = config.longStreamMode ? min(16, advice.gradientSteps) : advice.gradientSteps
                    if runGradForSeed && !covarianceFactor.isEmpty && n >= 64 && order >= 2 && order <= covarianceModels.count {
                        let gradSeed = irlsOut.models.last ?? seed.floatCoeffs
                        // Cholesky-whitened Quasi-Newton L-BFGS on smooth geometric-mean partitioned Rice NLL.
                        if mode == .ultra || !config.longStreamMode {
                            let lbfgsOut = MLOptimizer.optimizeLPCWhitenedLBFGS(
                                samples: sPtr,
                                count: n,
                                initialCoeffs: gradSeed,
                                choleskyFactor: covarianceFactor,
                                partWidth: 128,
                                steps: config.longStreamMode ? 14 : 18,
                                accelMode: fittingMode
                            )
                            allRefined.append(contentsOf: lbfgsOut.models)
                            if let ff = lbfgsOut.fisherFactor, let lm = lbfgsOut.models.first {
                                var existingModels = fisherSystemByOrder[order]?.models ?? []
                                existingModels.append(lm)
                                fisherSystemByOrder[order] = FisherSystem(
                                    factor: ff, matrixA: lbfgsOut.matrixA, rhsB: lbfgsOut.rhsB, models: existingModels
                                )
                            }
                        }

                        // Cholesky-whitened Adam with live exact Rice/escape outer EM updates.
                        if !config.longStreamMode || mode == .ultra {
                            let gradOut = MLOptimizer.optimizeLPCForRiceEntropy(
                                samples: sPtr,
                                count: n,
                                initialCoeffs: gradSeed,
                                choleskyFactor: covarianceFactor,
                                maxPartitionOrder: maxPOrder,
                                allowEscape: allowEscape,
                                steps: gradSteps,
                                accelMode: fittingMode,
                                trackRiceCost: config.refineFinalModels
                            )
                            allRefined.append(contentsOf: gradOut.models)
                            if let ff = gradOut.fisherFactor {
                                var existingModels = fisherSystemByOrder[order]?.models ?? []
                                if let gm = gradOut.models.last, !existingModels.contains(gm) {
                                    existingModels.append(gm)
                                }
                                fisherSystemByOrder[order] = FisherSystem(
                                    factor: ff, matrixA: gradOut.matrixA, rhsB: gradOut.rhsB, models: existingModels
                                )
                            }
                        }
                    }

                    let basePrec = max(3, seed.qlp.precision)
                    let precList: [Int] = (mode == .ultra && !config.longStreamMode)
                        ? Array(max(3, basePrec - 2)...min(15, basePrec + 2))
                        : Array(max(3, basePrec - 1)...min(15, basePrec + 1))
                    refinedBatch.append(contentsOf: expandQuantizedCandidates(
                        models: allRefined,
                        precisions: precList,
                        bothRounding: tryBothRounding,
                        shiftBias: false
                    ))
                }
            }
            // Also add Tikhonov/ridge-regularized high-order covariance models (~20 us each):
            // slight ridge damping reduces extreme tap magnitudes on ill-conditioned tonal blocks,
            // boosting QLP shift by +1..+2 bits for finer quantization precision.
            if (mode == .max || mode == .ultra) && !covarianceMatrixA.isEmpty {
                let ridgeLevels: [Double] = (mode == .ultra && !config.longStreamMode)
                    ? [1e-9, 1e-7, 1e-5, 1e-4, 1e-3]
                    : [1e-7, 1e-5, 1e-4]
                let ridgeSeeds = rankedModels().prefix((mode == .ultra && !config.longStreamMode) ? 3 : 1)
                for seed in ridgeSeeds where seed.qlp.order >= 12 {
                    let ord = seed.qlp.order
                    let ridgeModels = LPCSolver.ridgeCovarianceModels(
                        matrixA: covarianceMatrixA,
                        rhsB: covarianceRHSB,
                        order: ord,
                        relativeRidges: ridgeLevels
                    )
                    let basePrec = max(4, seed.qlp.precision)
                    let precList = config.longStreamMode
                        ? Array(max(4, basePrec - 1)...min(15, basePrec + 1))
                        : Array(max(4, basePrec - 2)...15)
                    refinedBatch.append(contentsOf: expandQuantizedCandidates(
                        models: ridgeModels,
                        precisions: precList,
                        bothRounding: !config.longStreamMode,
                        shiftBias: !config.longStreamMode
                    ))
                }
            }
            evaluateQLPCandidateBatch(refinedBatch)
        }

        // 6b. Multi-beam lattice quantization in BOTH L2 covariance metric AND Rice-Fisher metric,
        //     plus exact Box-Constrained QP + Box-Constrained Lattice search inside `[-2^(P-1), 2^(P-1)-1]`
        //     to unlock higher shifts (+1..+2 bits tap resolution) at the exact same or tighter precision!
        if (mode == .max || mode == .ultra) && !covarianceFactor.isEmpty && n >= 64 && fitsInt32 {
            let width = config.refineFinalModels ? 48 : (config.longStreamMode ? (mode == .ultra ? 18 : 12) : (mode == .ultra ? 24 : 10))
            let beamTopK = config.refineFinalModels ? 12 : (config.longStreamMode ? (mode == .ultra ? 4 : 3) : (mode == .ultra ? 6 : 3))
            let seeds = rankedModels().prefix(config.longStreamMode ? (mode == .ultra ? 2 : 1) : (mode == .ultra ? 4 : 3))
            var latticeBatch: [(qlp: QuantizedLPC, floatCoeffs: [Double])] = []

            for (seedIdx, seed) in seeds.enumerated() {
                let order = seed.qlp.order
                guard order <= covarianceModels.count else { continue }
                let modelsForOrder: [[Double]] = (config.longStreamMode || covarianceModels[order - 1] == seed.floatCoeffs)
                    ? [seed.floatCoeffs]
                    : [covarianceModels[order - 1], seed.floatCoeffs]

                for model in modelsForOrder {
                    guard let full = LPCSolver.quantize(coeffs: model, precision: 15) else { continue }
                    let optShift = max(0, min(full.shift, seed.qlp.shift))
                    var shiftSet = Set<Int>()
                    for sh in max(0, optShift - 2)...min(full.shift, optShift + 2) { shiftSet.insert(sh) }
                    if !config.longStreamMode {
                        for sh in max(0, full.shift - 3)...full.shift { shiftSet.insert(sh) }
                    }
                    if full.shift > 3 && (seed.totalBits < 7 * n || (!config.longStreamMode && advice.prioritizeZeroShift)) {
                        for lowSh in (mode == .ultra && !config.longStreamMode ? [0, 1, 2, 3] : [0, 1, 2]) where lowSh < full.shift {
                            shiftSet.insert(lowSh)
                        }
                    }
                    let shifts = config.refineFinalModels ? Array(0...full.shift) : shiftSet.sorted()
                    for shift in shifts {
                        let qList = LPCSolver.roundWithCovarianceTopK(
                            coeffs: model,
                            shift: shift,
                            factor: covarianceFactor,
                            beamWidth: width,
                            topK: beamTopK
                        )
                        for qlp in qList where evaluated.insert(qlp).inserted {
                            latticeBatch.append((qlp, model))
                        }
                    }
                }

                // Quantize BOTH the winning seed AND the converged Rice-EM / GeoMean / L-BFGS continuous
                // models in the converged Rice-Fisher metric L_W (fixing the blind spot where a better
                // continuous Rice-EM model lost under naive scalar rounding and never reached lattice search!).
                if let fisherSys = fisherSystemByOrder[order] {
                    let fisherL = fisherSys.factor
                    var fModels: [[Double]] = [seed.floatCoeffs]
                    let extraLimit = config.longStreamMode ? 1 : 2
                    for fm in fisherSys.models.reversed() {
                        if !fModels.contains(fm) {
                            fModels.append(fm)
                            if fModels.count >= 1 + extraLimit { break }
                        }
                    }
                    for (fmIdx, model) in fModels.enumerated() {
                        guard let full = LPCSolver.quantize(coeffs: model, precision: 15) else { continue }
                        let optShift = max(0, min(full.shift, seed.qlp.shift))
                        var fShiftSet = Set<Int>()
                        for sh in max(0, optShift - 1)...min(full.shift, optShift + 2) { fShiftSet.insert(sh) }
                        if !config.longStreamMode && fmIdx == 0 {
                            for sh in max(0, full.shift - 2)...full.shift { fShiftSet.insert(sh) }
                        }
                        if full.shift > 3 && (seed.totalBits < 7 * n || (!config.longStreamMode && advice.prioritizeZeroShift)) {
                            for lowSh in (mode == .ultra && !config.longStreamMode ? [0, 1, 2, 3] : [0, 1, 2]) where lowSh < full.shift {
                                fShiftSet.insert(lowSh)
                            }
                        }
                        let fShifts = (config.refineFinalModels && fmIdx == 0) ? Array(0...full.shift) : fShiftSet.sorted()
                        let bw = (fmIdx == 0) ? width : max(10, width / 2)
                        let tk = (fmIdx == 0) ? beamTopK : max(2, beamTopK / 2)
                        for shift in fShifts {
                            let qList = LPCSolver.roundWithCovarianceTopK(
                                coeffs: model,
                                shift: shift,
                                factor: fisherL,
                                beamWidth: bw,
                                topK: tk
                            )
                            for qlp in qList where evaluated.insert(qlp).inserted {
                                latticeBatch.append((qlp, model))
                            }
                        }
                    }

                    // Box-Constrained QP + Box-Constrained Fisher Lattice search:
                    // Solves exact convex box-QP inside `[-2^(P-1)/2^s, (2^(P-1)-1)/2^s]` for tighter precision
                    // or +1..+2 higher shift (doubling tap resolution at zero extra header cost!).
                    if mode == .ultra && seedIdx == 0 && !fisherSys.matrixA.isEmpty && order >= 4 {
                        let basePrec = max(3, min(15, seed.qlp.precision))
                        let baseShift = max(0, min(15, seed.qlp.shift))
                        let baseModel = fisherSys.models.last ?? seed.floatCoeffs
                        let boxPrecs = Array(max(3, basePrec - 1)...min(15, basePrec + 1))
                        let boxShifts = Array(baseShift...min(15, baseShift + 2))
                        let boxBeam = config.longStreamMode ? 12 : 18
                        for bp in boxPrecs {
                            for bsh in boxShifts {
                                let scale = Double(1 << bsh)
                                let lo = -Double(1 << (bp - 1)) / scale
                                let hi = Double((1 << (bp - 1)) - 1) / scale
                                // Only run Box-QP when at least one unconstrained tap exceeds the target box.
                                guard baseModel.contains(where: { $0 < lo || $0 > hi }) else { continue }
                                let boxA = LPCSolver.solveBoxQP(
                                    matrixA: fisherSys.matrixA, stride: order, rhsB: fisherSys.rhsB,
                                    order: order, initial: baseModel, lo: lo, hi: hi, sweeps: 32
                                )
                                let qList = LPCSolver.roundWithCovarianceTopK(
                                    coeffs: boxA, shift: bsh, factor: fisherL,
                                    beamWidth: boxBeam, topK: 3, maxPrecision: bp
                                )
                                for qlp in qList where evaluated.insert(qlp).inserted {
                                    latticeBatch.append((qlp, boxA))
                                }
                            }
                        }
                    }
                }
            }

            // Expanded zero-shift & low-shift (shift 0, 1, 2, 3) exact lattice search across ALL orders!
            // Half-integer (shift=1) and quarter-integer (shift=2) taps cut right-shift truncation bias
            // while storing coefficients in only 2..4 bits per tap.
            let runLowShiftSweep = config.longStreamMode
                ? (best.totalBits < 7 * n)
                : (advice.prioritizeZeroShift || best.totalBits < 8 * n)
            if runLowShiftSweep {
                let lowShiftOrders: [Int]
                if mode == .ultra && !config.longStreamMode {
                    lowShiftOrders = Array(1...covarianceModels.count)
                } else {
                    lowShiftOrders = [2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 14, 16, 18, 20, 24, 28, 32]
                        .filter { $0 <= covarianceModels.count }
                }
                for ord in lowShiftOrders {
                    let model = covarianceModels[ord - 1]
                    let zShifts: [Int] = config.refineFinalModels ? [0, 1, 2, 3, 4, 5]
                        : (mode == .ultra && !config.longStreamMode)
                            ? (ord <= 24 ? [0, 1, 2, 3] : [0, 1, 2])
                            : [0, 1]
                    for sh in zShifts {
                        let qList = LPCSolver.roundWithCovarianceTopK(
                            coeffs: model,
                            shift: sh,
                            factor: covarianceFactor,
                            beamWidth: config.refineFinalModels ? 32 : ((mode == .ultra && !config.longStreamMode && ord <= 24) ? 12 : 8),
                            topK: config.refineFinalModels ? 8 : ((mode == .ultra && !config.longStreamMode) ? 2 : 1)
                        )
                        for qlp in qList where evaluated.insert(qlp).inserted {
                            latticeBatch.append((qlp, model))
                        }
                    }
                }
            }

            // Low-shift fits often end in a long run of zero taps. Also
            // score the shortest equivalent predictor, paying for fewer
            // coefficients and warm-up samples. Its residuals must be
            // recomputed because the first partition starts earlier.
            var shorter: [(qlp: QuantizedLPC, floatCoeffs: [Double])] = []
            for (qlp, model) in latticeBatch where qlp.coeffs.last == 0 {
                guard let last = qlp.coeffs.lastIndex(where: { $0 != 0 }) else { continue }
                let reduced = QuantizedLPC(order: last + 1, precision: qlp.precision, shift: qlp.shift,
                                           coeffs: Array(qlp.coeffs.prefix(last + 1)))
                if evaluated.insert(reduced).inserted {
                    shorter.append((reduced, Array(model.prefix(last + 1))))
                }
            }
            evaluateQLPCandidateBatch(latticeBatch + shorter)
        }

        // 7. Joint header+residual multi-step, pairwise (opposite & same sign), triple, clamp & half-LSB
        //    integer coordinate-descent refinement on top distinct orders.
        if coordDescentPasses > 0 {
            var cdSeeds = Array(rankedModels().prefix(coordDescentTopK))
            // If the current overall best subframe is an LPC not in cdSeeds (e.g. a quick zero-shift winner), include it!
            if case .lpc(let bestQLP, _, _, let bestEnc) = best.payload {
                if !cdSeeds.contains(where: { $0.qlp == bestQLP }) {
                    cdSeeds.append(ScoredQLP(qlp: bestQLP, floatCoeffs: [], partitionOrder: bestEnc.partitionOrder, totalBits: best.totalBits))
                }
            }

            // Extract top-2 correlated non-adjacent lag gaps from the signal covariance matrix
            // so pairwise CD can jump along pitch-lag diagonal valleys.
            var pitchGaps: [Int] = []
            if !covarianceMatrixA.isEmpty && covarianceRHSB.count >= 4 {
                let strideA = covarianceRHSB.count
                let a00 = max(1e-9, covarianceMatrixA[0])
                var lagScores: [(gap: Int, corr: Double)] = []
                for g in 2..<min(strideA, 16) {
                    lagScores.append((g, abs(covarianceMatrixA[g * strideA]) / a00))
                }
                lagScores.sort { $0.corr > $1.corr }
                pitchGaps = Array(lagScores.prefix(2).map(\.gap))
            }

            for (seedIdx, seed) in cdSeeds.enumerated() {
                let refinedQLP: QuantizedLPC
                if fitsInt32 {
                    let order = seed.qlp.order
                    let initOK = i32.withUnsafeBufferPointer { sPtr in
                        LPCSolver.computeResiduals(samples: sPtr, count: n, qlp: seed.qlp, into: &residualsBuf)
                    }
                    guard initOK else { continue }
                    let initialResCost = residualsBuf.withUnsafeBufferPointer { rPtr in
                        RiceCoder.estimateBits(
                            residuals: rPtr,
                            blocksize: n,
                            predictorOrder: order,
                            maxPartitionOrder: min(maxPOrder, 12),
                            allowEscape: allowEscape
                        )
                    }
                    // Give full pass depth (including triples & pitch-lag pairs) to the #1 seed, lighter passes to runners-up.
                    let passesForSeed = (seedIdx == 0) ? coordDescentPasses : min(2, coordDescentPasses)
                    let gapsForSeed = (seedIdx == 0 && (mode == .max || mode == .ultra)) ? pitchGaps : []
                    let (ref, _) = i32.withUnsafeBufferPointer { sPtr in
                        LPCSolver.refineQuantized(
                            samples: sPtr,
                            count: n,
                            initial: seed.qlp,
                            maxPartitionOrder: maxPOrder,
                            allowEscape: allowEscape,
                            maxPasses: passesForSeed,
                            enablePairwise: (mode == .max || mode == .ultra) && (!config.longStreamMode || seedIdx == 0),
                            initialCost: initialResCost,
                            correlatedGaps: gapsForSeed
                        )
                    }
                    refinedQLP = ref
                } else {
                    refinedQLP = wide.withUnsafeBufferPointer { sPtr in
                        LPCSolver.refineQuantizedWide(
                            samples: sPtr,
                            count: n,
                            initial: seed.qlp,
                            maxPartitionOrder: maxPOrder,
                            allowEscape: allowEscape,
                            maxPasses: min(2, coordDescentPasses)
                        )
                    }
                }

                // Evaluate refined QLP, trimming trailing zero taps AND testing short backward order
                // truncation (order-1 .. order-3) when trailing taps are weak (saves subBPS+precision bits/tap).
                var qlpVariants = [refinedQLP]
                var seenVar = Set<QuantizedLPC>([refinedQLP])
                var trimmed = refinedQLP.coeffs
                while trimmed.count > 1 && trimmed.last == 0 {
                    trimmed.removeLast()
                    let v = LPCSolver.compactQuantized(
                        QuantizedLPC(order: trimmed.count, precision: refinedQLP.precision, shift: refinedQLP.shift, coeffs: trimmed)
                    )
                    if seenVar.insert(v).inserted { qlpVariants.append(v) }
                }
                if (mode == .max || mode == .ultra) && seedIdx == 0 && refinedQLP.order >= 8 {
                    for drop in 1...min(3, refinedQLP.order - 1) {
                        let sub = Array(refinedQLP.coeffs.prefix(refinedQLP.order - drop))
                        if sub.allSatisfy({ $0 == 0 }) { continue }
                        let v = LPCSolver.compactQuantized(
                            QuantizedLPC(order: sub.count, precision: refinedQLP.precision, shift: refinedQLP.shift, coeffs: sub)
                        )
                        if seenVar.insert(v).inserted { qlpVariants.append(v) }
                    }
                }

                for candQLP in qlpVariants {
                    let candOrder = candQLP.order
                    let ok: Bool
                    if fitsInt32 {
                        ok = i32.withUnsafeBufferPointer { sPtr in
                            LPCSolver.computeResiduals(samples: sPtr, count: n, qlp: candQLP, into: &residualsBuf)
                        }
                    } else {
                        ok = wide.withUnsafeBufferPointer { sPtr in
                            LPCSolver.computeResidualsWide(samples: sPtr, count: n, qlp: candQLP, into: &residualsBuf)
                        }
                    }
                    guard ok else { continue }
                    let enc = residualsBuf.withUnsafeBufferPointer { rPtr in
                        RiceCoder.optimize(
                            residuals: rPtr,
                            blocksize: n,
                            predictorOrder: candOrder,
                            maxPartitionOrder: maxPOrder,
                            allowEscape: allowEscape,
                            exactAllK: true
                        )
                    }
                    let headerBits = baseHeaderBits + candOrder * (subBPS + candQLP.precision) + 9
                    let total = headerBits + enc.totalBits
                    if total < best.totalBits {
                        let warmup = Array(wide[0..<candOrder])
                        let rCopy = Array(residualsBuf[0..<(n - candOrder)])
                        best = EncodedSubframe(
                            wastedBits: wasted,
                            subframeBPS: subBPS,
                            totalBits: total,
                            payload: .lpc(qlp: candQLP, warmup: warmup, residuals: rCopy, encoding: enc)
                        )
                    }
                }
            }
        }

        return best
    }

    private struct LPCEvalResult {
        let qlp: QuantizedLPC
        let residuals: [Int32]
        let encoding: ResidualEncoding
        let totalBits: Int
    }

    private static func defaultQLPPrecision(blocksize: Int, bps: Int, mode: SearchMode) -> Int {
        if blocksize <= 192 { return 7 }
        if blocksize <= 384 { return 9 }
        if blocksize <= 576 { return 10 }
        if blocksize <= 1152 { return mode == .screening ? 11 : 12 }
        if blocksize <= 2304 { return mode == .screening ? 12 : 13 }
        if blocksize <= 4608 { return mode == .screening ? 13 : 14 }
        return min(15, max(12, bps >= 24 ? 15 : 14))
    }

    /// Computes exact FLAC fixed predictor (order 0..4) residuals in `Int64`, excluding Int32.min per RFC 9639 §9.2.7.3.
    private static func computeFixedResiduals(
        samples: [Int64],
        count n: Int,
        order: Int,
        into residuals: inout [Int32]
    ) -> Bool {
        let int32Min = Int64(Int32.min)
        let int32Max = Int64(Int32.max)
        for i in order..<n {
            let pred: Int64
            switch order {
            case 0:
                pred = 0
            case 1:
                pred = samples[i - 1]
            case 2:
                pred = 2 &* samples[i - 1] &- samples[i - 2]
            case 3:
                pred = 3 &* samples[i - 1] &- 3 &* samples[i - 2] &+ samples[i - 3]
            case 4:
                pred = 4 &* samples[i - 1] &- 6 &* samples[i - 2] &+ 4 &* samples[i - 3] &- samples[i - 4]
            default:
                return false
            }
            let r = samples[i] - pred
            if r <= int32Min || r > int32Max {
                return false
            }
            residuals[i - order] = Int32(r)
        }
        return true
    }
}

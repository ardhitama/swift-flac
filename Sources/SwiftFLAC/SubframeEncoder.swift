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
        var rawCandidates: [[Double]] = []
        rawCandidates.reserveCapacity(12)

        func appendTop(_ coeffsList: [[Double]], _ errors: [Double], scale: Double, limit: Int) {
            guard !coeffsList.isEmpty else { return }
            var scored: [(idx: Int, score: Double)] = []
            scored.reserveCapacity(coeffsList.count)
            for idx in 0..<coeffsList.count {
                let score = LPCSolver.estimateSubframeBitsFromError(
                    error: errors[idx] * scale,
                    blocksize: n,
                    order: idx + 1,
                    subframeBPS: subBPS,
                    precision: defaultPrecision
                )
                scored.append((idx, score))
            }
            scored.sort { $0.score < $1.score }
            let take = min(limit, scored.count)
            for i in 0..<take { rawCandidates.append(coeffsList[scored[i].idx]) }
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

        for floatCoeffs in rawCandidates {
            guard let rawQLP = LPCSolver.quantize(coeffs: floatCoeffs, precision: defaultPrecision) else { continue }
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
                windows = ApodizationWindow.balancedSet()
                perWindowOrders = 2
                topKToEvaluate = 8
                precisionRange = (n <= 1024) ? Array(7...15) : Array(max(8, defaultPrecision - 1)...15)
                tryBothRounding = false
                tryShiftBias = false
                tryBurg = true
                tryCovariance = true
                irlsIterations = 4
                irlsTopK = 1
                coordDescentPasses = 1
                coordDescentTopK = 1
            } else {
                windows = ApodizationWindow.maxSet(blocksize: n)
                perWindowOrders = 4
                topKToEvaluate = 18
                precisionRange = (n <= 1024) ? Array(5...15) : Array(max(6, defaultPrecision - 4)...15)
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
        var rawCandidates: [[Double]] = []
        rawCandidates.reserveCapacity(windows.count * perWindowOrders + 20)

        func appendTopOrders(coeffsList: [[Double]], errors: [Double], scale: Double, count limit: Int) {
            guard !coeffsList.isEmpty else { return }
            var scored: [(idx: Int, score: Double)] = []
            scored.reserveCapacity(coeffsList.count)
            for idx in 0..<coeffsList.count {
                let order = idx + 1
                let err = errors[idx] * scale
                let score = LPCSolver.estimateSubframeBitsFromError(
                    error: err,
                    blocksize: n,
                    order: order,
                    subframeBPS: subBPS,
                    precision: defaultPrecision
                )
                scored.append((idx, score))
            }
            scored.sort { $0.score < $1.score }
            let take = min(limit, scored.count)
            var included = Set<Int>()
            for i in 0..<take {
                let idx = scored[i].idx
                included.insert(idx)
                rawCandidates.append(coeffsList[idx])
            }
            // Include the highest order in max/ultra and any ML-advised preferred orders.
            if (mode == .max || mode == .ultra) && coeffsList.count >= 16 {
                let hi = coeffsList.count - 1
                if included.insert(hi).inserted {
                    rawCandidates.append(coeffsList[hi])
                }
            }
            for pref in advice.preferredOrders {
                let idx = pref - 1
                if idx >= 0 && idx < coeffsList.count && included.insert(idx).inserted {
                    rawCandidates.append(coeffsList[idx])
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

        for floatCoeffs in rawCandidates {
            let order = floatCoeffs.count
            guard let rawQLP = LPCSolver.quantize(coeffs: floatCoeffs, precision: defaultPrecision) else { continue }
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
        var bestByOrderFinal = [Int: ScoredQLP]()
        var fisherFactorByOrder = [Int: [Double]]()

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

        // Batch-evaluate all selected finalist models across precisions/roundings/shift-biases!
        let initialBatch = expandQuantizedCandidates(
            models: selectedCoeffs,
            precisions: precisionRange,
            bothRounding: tryBothRounding,
            shiftBias: tryShiftBias
        )
        evaluateQLPCandidateBatch(initialBatch)

        // 6. Exact FLAC partition-aware AMX-accelerated IRLS + Cholesky-whitened differentiable
        //    Rice-entropy optimization (MLOptimizer) on top distinct orders!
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
                        accelMode: fittingMode
                    )
                    if let wf = irlsOut.weightedFactor {
                        fisherFactorByOrder[order] = wf
                    }

                    var allRefined = irlsOut.models
                    let runGradForSeed = runMLGrad && (!config.longStreamMode || seedIdx == 0)
                    let gradSteps = config.longStreamMode ? min(14, advice.gradientSteps) : advice.gradientSteps
                    if runGradForSeed && !covarianceFactor.isEmpty && n >= 64 && order >= 2 && order <= covarianceModels.count {
                        let gradSeed = irlsOut.models.last ?? seed.floatCoeffs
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
                            fisherFactorByOrder[order] = ff
                        }
                    }

                    let basePrec = max(5, seed.qlp.precision)
                    let precList: [Int] = (mode == .ultra && !config.longStreamMode)
                        ? Array(max(5, basePrec - 2)...min(15, basePrec + 2))
                        : Array(max(5, basePrec - 1)...min(15, basePrec + 1))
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
                let ridgeLevels: [Double] = (mode == .ultra && !config.longStreamMode) ? [1e-9, 1e-7, 1e-5, 1e-4] : [1e-7, 1e-5]
                let ridgeSeeds = rankedModels().prefix((mode == .ultra && !config.longStreamMode) ? 3 : 1)
                for seed in ridgeSeeds where seed.qlp.order >= 12 {
                    let ord = seed.qlp.order
                    let ridgeModels = LPCSolver.ridgeCovarianceModels(
                        matrixA: covarianceMatrixA,
                        rhsB: covarianceRHSB,
                        order: ord,
                        relativeRidges: ridgeLevels
                    )
                    let basePrec = max(5, seed.qlp.precision)
                    let precList = config.longStreamMode
                        ? Array(max(6, basePrec - 1)...min(15, basePrec + 1))
                        : Array(max(5, basePrec - 2)...15)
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
        //     plus expanded zero-shift / low-shift exact integer search!
        if (mode == .max || mode == .ultra) && !covarianceFactor.isEmpty && n >= 64 && fitsInt32 {
            let width = config.refineFinalModels ? 48 : (config.longStreamMode ? 8 : (mode == .ultra ? 24 : 10))
            let beamTopK = config.refineFinalModels ? 12 : (config.longStreamMode ? 2 : (mode == .ultra ? 6 : 3))
            let seeds = rankedModels().prefix(config.longStreamMode ? 1 : (mode == .ultra ? 4 : 3))
            var latticeBatch: [(qlp: QuantizedLPC, floatCoeffs: [Double])] = []

            for (seedIdx, seed) in seeds.enumerated() {
                let order = seed.qlp.order
                guard order <= covarianceModels.count else { continue }
                let modelsForOrder: [[Double]] = (config.longStreamMode || covarianceModels[order - 1] == seed.floatCoeffs)
                    ? [seed.floatCoeffs]
                    : [covarianceModels[order - 1], seed.floatCoeffs]

                for model in modelsForOrder {
                    guard let full = LPCSolver.quantize(coeffs: model, precision: 15) else { continue }
                    var shifts = Array(max(0, full.shift - (config.longStreamMode ? 2 : 3))...full.shift)
                    if full.shift > 3 && (seed.totalBits < 7 * n || (!config.longStreamMode && advice.prioritizeZeroShift)) {
                        for lowSh in (mode == .ultra && !config.longStreamMode ? [0, 1, 2, 3] : [0, 1, 2]) where !shifts.contains(lowSh) && lowSh < full.shift {
                            shifts.append(lowSh)
                        }
                    }
                    if config.refineFinalModels { shifts = Array(0...full.shift) }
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

                // Also quantize the best IRLS/ML-optimized model in its Rice-Fisher metric L_W!
                if (!config.longStreamMode || seedIdx == 0), let fisherL = fisherFactorByOrder[order] {
                    let model = seed.floatCoeffs
                    if let full = LPCSolver.quantize(coeffs: model, precision: 15) {
                        var fShifts = Array(max(0, full.shift - (config.longStreamMode ? 1 : 2))...full.shift)
                        if full.shift > 3 && (seed.totalBits < 7 * n || (!config.longStreamMode && advice.prioritizeZeroShift)) {
                            for lowSh in (mode == .ultra && !config.longStreamMode ? [0, 1, 2, 3] : [0, 1, 2]) where !fShifts.contains(lowSh) && lowSh < full.shift {
                                fShifts.append(lowSh)
                            }
                        }
                        if config.refineFinalModels { fShifts = Array(0...full.shift) }
                        for shift in fShifts {
                            let qList = LPCSolver.roundWithCovarianceTopK(
                                coeffs: model,
                                shift: shift,
                                factor: fisherL,
                                beamWidth: width,
                                topK: beamTopK
                            )
                            for qlp in qList where evaluated.insert(qlp).inserted {
                                latticeBatch.append((qlp, model))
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
                    // Give full pass depth (including triples) to the #1 seed, lighter passes to runners-up.
                    let passesForSeed = (seedIdx == 0) ? coordDescentPasses : min(2, coordDescentPasses)
                    let (ref, _) = i32.withUnsafeBufferPointer { sPtr in
                        LPCSolver.refineQuantized(
                            samples: sPtr,
                            count: n,
                            initial: seed.qlp,
                            maxPartitionOrder: maxPOrder,
                            allowEscape: allowEscape,
                            maxPasses: passesForSeed,
                            enablePairwise: !config.longStreamMode && (mode == .max || mode == .ultra),
                            initialCost: initialResCost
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

                // Evaluate refined QLP (and also try trimming trailing zero taps if any emerged!).
                var qlpVariants = [refinedQLP]
                var trimmed = refinedQLP.coeffs
                while trimmed.count > 1 && trimmed.last == 0 {
                    trimmed.removeLast()
                    qlpVariants.append(LPCSolver.compactQuantized(
                        QuantizedLPC(order: trimmed.count, precision: refinedQLP.precision, shift: refinedQLP.shift, coeffs: trimmed)
                    ))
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

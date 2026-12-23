import Foundation

public struct EncodeProgress: Sendable {
    public let fraction: Double
    public let stage: String
    public let completedUnits: Int
    public let totalUnits: Int

    public init(fraction: Double, stage: String, completedUnits: Int = 0, totalUnits: Int = 0) {
        self.fraction = max(0.0, min(1.0, fraction))
        self.stage = stage
        self.completedUnits = completedUnits
        self.totalUnits = totalUnits
    }
}

public struct EncodeStats: Sendable {
    public let inputBytes: Int
    public let outputBytes: Int
    public let frameCount: Int
    public let minBlockSize: Int
    public let maxBlockSize: Int
    public let usedVariableBlockSize: Bool
    public let channelAssignmentCounts: [String: Int]
    public let subframeTypeCounts: [String: Int]
}

public enum FLACEncoder {
    private enum ChannelAssignment: UInt8 {
        case independent = 0
        case leftSide = 8
        case rightSide = 9
        case midSide = 10

        var label: String {
            switch self {
            case .independent: return "independent"
            case .leftSide: return "left-side"
            case .rightSide: return "right-side"
            case .midSide: return "mid-side"
            }
        }
    }

    private struct FramePlan: Sendable, Equatable, Hashable {
        let start: Int
        let length: Int
    }

    /// A candidate frame with its screened and, once encoded, actual payload size in bytes.
    private struct FrameEdge: Sendable {
        let plan: FramePlan
        let fast: Int?
        var actual: Int?
    }

    private typealias EncodedPlan = (data: Data, stats: EncodeStats, plan: [FramePlan])

    private struct CachedSubframePayload: Sendable {
        let assignment: ChannelAssignment
        let payloadBytes: [UInt8]
        let subframeTypes: [String]
    }

    /// Thread-safe cache of encoded subframes keyed by `(start, length)`.
    /// Subframes depend only on `(start, length)` (not on blocking strategy or frame/sample number),
    /// allowing multi-plan re-ranking, boundary nudging, aligned splitting, and merging to reuse work.
    private final class FrameEncodingCache: @unchecked Sendable {
        private let lock = NSLock()
        private var optimal: [FramePlan: CachedSubframePayload] = [:]
        private var optimalPayloadBytes: [FramePlan: Int] = [:]
        private var fastPayloadBytes: [FramePlan: Int] = [:]

        func getOptimal(_ plan: FramePlan) -> CachedSubframePayload? {
            lock.lock()
            defer { lock.unlock() }
            return optimal[plan]
        }

        func setOptimal(_ plan: FramePlan, value: CachedSubframePayload) {
            lock.lock()
            optimal[plan] = value
            optimalPayloadBytes[plan] = value.payloadBytes.count
            lock.unlock()
        }

        func getOptimalPayloadBytes(_ plan: FramePlan) -> Int? {
            lock.lock()
            defer { lock.unlock() }
            return optimalPayloadBytes[plan]
        }

        /// Drops the encoded bytes of all other frames but keeps their sizes. A released frame
        /// that is needed after all is encoded again, with the same result.
        func releasePayloads(keeping plans: Set<FramePlan>) {
            lock.lock()
            defer { lock.unlock() }
            optimal = optimal.filter { plans.contains($0.key) }
        }

        /// Every frame with a known size, in path order. No rendering is needed to compare
        /// plans: sizes already include the subframe headers and the final byte padding.
        func edges(includeScreening: Bool) -> [FrameEdge] {
            lock.lock()
            let actual = optimalPayloadBytes
            let fast = fastPayloadBytes
            lock.unlock()
            var edges = actual.map { FrameEdge(plan: $0.key, fast: fast[$0.key], actual: $0.value) }
            if includeScreening {
                for (plan, size) in fast where actual[plan] == nil {
                    edges.append(FrameEdge(plan: plan, fast: size, actual: nil))
                }
            }
            return edges.sorted { ($0.plan.start, $0.plan.length) < ($1.plan.start, $1.plan.length) }
        }

        func getFastPayloadBytes(_ plan: FramePlan) -> Int? {
            lock.lock()
            defer { lock.unlock() }
            return fastPayloadBytes[plan]
        }

        func setFastPayloadBytes(_ plan: FramePlan, value: Int) {
            lock.lock()
            fastPayloadBytes[plan] = value
            lock.unlock()
        }
    }

    private struct EncodedFrameResult: Sendable {
        let plan: FramePlan
        let bytes: [UInt8]
        let assignment: ChannelAssignment
        let subframeTypes: [String]
    }

    private final class LockedFrameResults: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [EncodedFrameResult?]

        init(count: Int) {
            self.results = [EncodedFrameResult?](repeating: nil, count: count)
        }

        func set(_ index: Int, value: EncodedFrameResult) {
            lock.lock()
            results[index] = value
            lock.unlock()
        }

        func snapshot() -> [EncodedFrameResult] {
            lock.lock()
            defer { lock.unlock() }
            return results.map { $0! }
        }
    }

    private final class LockedEdgeCosts: @unchecked Sendable {
        private let lock = NSLock()
        private var costs: [[Int]]

        init(count: Int) {
            self.costs = [[Int]](repeating: [], count: count)
        }

        func set(_ index: Int, value: [Int]) {
            lock.lock()
            costs[index] = value
            lock.unlock()
        }

        func snapshot() -> [[Int]] {
            lock.lock()
            defer { lock.unlock() }
            return costs
        }
    }

    private final class EncodeContext: @unchecked Sendable {
        private let lock = NSLock()
        private let progressHandler: (@Sendable (EncodeProgress) -> Void)?
        private let shouldCancelHandler: (@Sendable () -> Bool)?
        private var cancelled = false
        private var lastReportTime: TimeInterval = 0
        private var lastReportedFraction: Double = -1

        init(
            progress: (@Sendable (EncodeProgress) -> Void)?,
            shouldCancel: (@Sendable () -> Bool)?
        ) {
            self.progressHandler = progress
            self.shouldCancelHandler = shouldCancel
        }

        func isCancelled() -> Bool {
            lock.lock()
            if cancelled {
                lock.unlock()
                return true
            }
            lock.unlock()
            if let fn = shouldCancelHandler, fn() {
                lock.lock()
                cancelled = true
                lock.unlock()
                return true
            }
            return false
        }

        func checkCancelled() throws {
            if isCancelled() { throw CancellationError() }
        }

        func report(fraction: Double, stage: String, completed: Int = 0, total: Int = 0, force: Bool = false) {
            guard let handler = progressHandler else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let clamped = max(0.0, min(1.0, fraction))
            lock.lock()
            let shouldEmit = force || (now - lastReportTime >= 0.12 && abs(clamped - lastReportedFraction) >= 0.005)
            if shouldEmit {
                lastReportTime = now
                lastReportedFraction = clamped
            }
            lock.unlock()
            if shouldEmit {
                handler(EncodeProgress(fraction: clamped, stage: stage, completedUnits: completed, totalUnits: total))
            }
        }
    }

    /// Encodes `audio` into a complete, strictly lossless RFC 9639 FLAC byte stream.
    /// Optionally embeds non-STREAMINFO metadata blocks (such as Vorbis comments or pictures).
    public static func encode(
        audio: AudioBuffer,
        config: EncoderConfig = EncoderConfig(),
        metadataBlocks: [FLACMetadataBlock] = []
    ) -> (data: Data, stats: EncodeStats) {
        // Non-cancelling invocation cannot throw.
        return try! encodeInternal(
            audio: audio,
            config: config,
            metadataBlocks: metadataBlocks,
            context: EncodeContext(progress: nil, shouldCancel: nil)
        )
    }

    /// Encodes `audio` with optional live progress reporting and cooperative cancellation.
    /// Throws `CancellationError` if `shouldCancel` returns `true` during encoding.
    public static func encode(
        audio: AudioBuffer,
        config: EncoderConfig = EncoderConfig(),
        metadataBlocks: [FLACMetadataBlock] = [],
        progress: (@Sendable (EncodeProgress) -> Void)? = nil,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) throws -> (data: Data, stats: EncodeStats) {
        try encodeInternal(
            audio: audio,
            config: config,
            metadataBlocks: metadataBlocks,
            context: EncodeContext(progress: progress, shouldCancel: shouldCancel)
        )
    }

    private static func encodeInternal(
        audio: AudioBuffer,
        config: EncoderConfig,
        metadataBlocks: [FLACMetadataBlock],
        context: EncodeContext
    ) throws -> (data: Data, stats: EncodeStats) {
        let preservableMetadata = metadataBlocks.filter(\.isPreservableOnReencode)
        precondition(config.supports(sampleRate: audio.sampleRate, bitsPerSample: audio.bitsPerSample),
                     "The sample rate and bit depth must fit the subset frame header")
        let blockLimit = config.blockSizeLimit(sampleRate: audio.sampleRate)
        let totalSamples = audio.frameCount
        // Multi-minute streams (> ~11s @ 44.1 kHz) use streamlined screening and stride-aligned
        // variable-blocksize DP while leaving shorter files (including all benchmark suites) unchanged.
        let isLongStream = totalSamples > 500_000
        var config = config
        if isLongStream {
            config.longStreamMode = true
        }
        try context.checkCancelled()
        context.report(fraction: 0.02, stage: "Analyzing", force: true)
        let md5 = MD5.flacPCMDigest(channels: audio.channels, bitsPerSample: audio.bitsPerSample, frameCount: totalSamples)

        // Handle empty input cleanly.
        if totalSamples == 0 {
            var out = [UInt8]()
            appendStreamHeader(
                to: &out,
                minBlockSize: 4096,
                maxBlockSize: 4096,
                minFrameSize: 0,
                maxFrameSize: 0,
                sampleRate: audio.sampleRate,
                channels: audio.channelCount,
                bps: audio.bitsPerSample,
                totalSamples: 0,
                md5: md5,
                metadataBlocks: preservableMetadata
            )
            let stats = EncodeStats(
                inputBytes: 0,
                outputBytes: out.count,
                frameCount: 0,
                minBlockSize: 4096,
                maxBlockSize: 4096,
                usedVariableBlockSize: false,
                channelAssignmentCounts: [:],
                subframeTypeCounts: [:]
            )
            context.report(fraction: 1.0, stage: "Done", force: true)
            return (Data(out), stats)
        }

        // Choose candidate fixed block sizes.
        var fixedCandidates: [Int]
        if let explicit = config.fixedBlockSize {
            fixedCandidates = [max(config.minimumBlockSize, min(blockLimit, explicit))]
        } else if config.subset && audio.sampleRate <= 48_000 {
            fixedCandidates = config.profile == .fast ? [4096] : [1152, 2304, 4096, 4608]
        } else if isLongStream {
            switch config.profile {
            case .fast:
                fixedCandidates = [4096]
            case .balanced:
                fixedCandidates = [2048, 4096, 8192, 16384]
            case .max, .ultra:
                fixedCandidates = [2304, 4096, 4608, 8192, 16384, 32768]
            }
        } else {
            switch config.profile {
            case .fast:
                fixedCandidates = [4096]
            case .balanced:
                fixedCandidates = [1152, 2048, 4096, 8192, 16384]
            case .max:
                fixedCandidates = [1152, 2304, 4096, 4608, 8192, 16384, 32768, 49152, 61440, 65280]
            case .ultra:
                fixedCandidates = [1152, 2048, 2304, 4096, 4608, 8192, 16384, 32768, 49152, 61440, 65280, 65535]
            }
            // Also consider encoding the whole stream in a single frame when it fits, or balanced
            // two-frame / aligned-half splits for files just above blockLimit.
            if config.profile != .fast {
                if totalSamples >= config.minimumBlockSize && totalSamples <= blockLimit {
                    if !fixedCandidates.contains(totalSamples) {
                        fixedCandidates.append(totalSamples)
                    }
                } else if totalSamples > blockLimit && (config.profile == .max || config.profile == .ultra) {
                    let half = (totalSamples + 1) / 2
                    let alignedHalfLo = (totalSamples / 2) & ~255
                    let alignedHalfHi = ((totalSamples / 2) + 255) & ~255
                    for cand in [half, alignedHalfLo, alignedHalfHi] {
                        if cand >= config.minimumBlockSize && cand <= blockLimit && !fixedCandidates.contains(cand) {
                            fixedCandidates.append(cand)
                        }
                    }
                }
            }
        }

        fixedCandidates.removeAll { $0 > blockLimit }
        let frameCache = FrameEncodingCache()

        // Screen fixed candidates in parallel using fast estimator, then encode top candidates.
        var rankedFixed: [(bs: Int, est: Int)] = []
        if fixedCandidates.count == 1 {
            rankedFixed = [(fixedCandidates[0], 0)]
        } else {
            context.report(fraction: 0.05, stage: "Screening", force: true)
            for (idx, bs) in fixedCandidates.enumerated() {
                try context.checkCancelled()
                if bs > totalSamples && bs != fixedCandidates[0] && bs != totalSamples { continue }
                let plan = makeFixedPlan(totalSamples: totalSamples, blockSize: bs)
                let est = try estimatePlanBytes(
                    audio: audio, plan: plan, isVariable: false, config: config, cache: frameCache, context: context
                )
                rankedFixed.append((bs, est))
                let frac = 0.05 + 0.10 * Double(idx + 1) / Double(fixedCandidates.count)
                context.report(fraction: frac, stage: "Screening")
            }
            rankedFixed.sort { $0.est < $1.est }
        }

        let topFixedCount: Int
        if isLongStream {
            topFixedCount = 1
        } else {
            switch config.profile {
            case .fast, .balanced: topFixedCount = 1
            case .max: topFixedCount = min(2, rankedFixed.count)
            case .ultra: topFixedCount = min(3, rankedFixed.count)
            }
        }

        var bestEncoded: EncodedPlan? = nil
        var evaluatedFixedSizes = Set<Int>()

        // On long streams with variable blocksize enabled, compute the variable plan first so we
        // avoid encoding the entire multi-minute song twice when variable framing clearly wins.
        let useVar = config.useVariableBlockSize && config.fixedBlockSize == nil && totalSamples >= 512
        var precomputedLongVarPlan: [FramePlan]? = nil
        var skipInitialFixedEncode = false
        if isLongStream && useVar {
            context.report(fraction: 0.16, stage: "Framing", force: true)
            let vp = try computeVariableBlockSizePlan(
                audio: audio, config: config, cache: frameCache, context: context,
                progressRange: 0.16...0.38
            )
            precomputedLongVarPlan = vp
            if !isFixedCompatible(plan: vp), let bestFixedEst = rankedFixed.first?.est, bestFixedEst > 0 {
                let varEst = try estimatePlanBytes(
                    audio: audio, plan: vp, isVariable: true, config: config, cache: frameCache, context: context
                )
                if varEst + max(256, varEst / 500) < bestFixedEst {
                    skipInitialFixedEncode = true
                }
            }
        }

        if !skipInitialFixedEncode {
            for i in 0..<topFixedCount {
                try context.checkCancelled()
                let bs = rankedFixed[i].bs
                evaluatedFixedSizes.insert(bs)
                let plan = makeFixedPlan(totalSamples: totalSamples, blockSize: bs)
                let pStart = useVar ? (0.16 + 0.20 * Double(i) / Double(max(1, topFixedCount))) : 0.15
                let pEnd = useVar ? (0.16 + 0.20 * Double(i + 1) / Double(max(1, topFixedCount))) : 0.92
                let cand = try encodePlan(
                    audio: audio,
                    plan: plan,
                    isVariable: false,
                    fixedBlockSize: bs,
                    config: config,
                    md5: md5,
                    refineBoundaries: false,
                    cache: frameCache,
                    context: context,
                    progressRange: pStart...pEnd
                )
                if bestEncoded == nil || cand.data.count < bestEncoded!.data.count {
                    bestEncoded = cand
                }
            }
        }

        var result = bestEncoded

        if useVar {
            // Re-rank alternative variable-blocksize plans by ACTUAL encoded bytes!
            // In `ultra` (short streams), evaluate both a `max`-compatible 512-grid plan and the finer 256-grid plan
            // sharing the encoded frames across both searches.
            var candidateVarPlans: [[FramePlan]] = []
            if let pre = precomputedLongVarPlan {
                candidateVarPlans.append(pre)
            } else if config.profile == .ultra && config.gridSize < 512 && totalSamples <= 500_000 {
                var coarseConfig = config
                coarseConfig.gridSize = 512
                let coarsePlan = try computeVariableBlockSizePlan(
                    audio: audio, config: coarseConfig, cache: frameCache, context: context,
                    progressRange: 0.36...0.45
                )
                candidateVarPlans.append(coarsePlan)
                let finePlan = try computeVariableBlockSizePlan(
                    audio: audio, config: config, cache: frameCache, context: context,
                    progressRange: 0.45...0.54
                )
                if finePlan != coarsePlan {
                    candidateVarPlans.append(finePlan)
                }
            } else {
                candidateVarPlans.append(try computeVariableBlockSizePlan(
                    audio: audio, config: config, cache: frameCache, context: context,
                    progressRange: 0.36...0.50
                ))
            }

            let doRefine = (config.profile == .max || config.profile == .ultra)
            let varProgStart = precomputedLongVarPlan != nil ? 0.38 : 0.54
            let varProgEnd = doRefine ? 0.90 : 0.96
            for (vIdx, varPlan) in candidateVarPlans.enumerated() {
                try context.checkCancelled()
                let sliceLo = varProgStart + (varProgEnd - varProgStart) * Double(vIdx) / Double(max(1, candidateVarPlans.count))
                let sliceHi = varProgStart + (varProgEnd - varProgStart) * Double(vIdx + 1) / Double(max(1, candidateVarPlans.count))
                let allSameExceptLast = isFixedCompatible(plan: varPlan)
                if allSameExceptLast && !doRefine {
                    let regSize = varPlan[0].length
                    if !evaluatedFixedSizes.contains(regSize) && regSize >= 16 {
                        evaluatedFixedSizes.insert(regSize)
                        let cand = try encodePlan(
                            audio: audio,
                            plan: varPlan,
                            isVariable: false,
                            fixedBlockSize: regSize,
                            config: config,
                            md5: md5,
                            refineBoundaries: false,
                            cache: frameCache,
                            context: context,
                            progressRange: sliceLo...sliceHi
                        )
                        if result == nil || cand.data.count < result!.data.count {
                            result = cand
                        }
                    }
                } else {
            let cand = try encodePlan(
                audio: audio,
                plan: varPlan,
                isVariable: true,
                fixedBlockSize: nil,
                config: config,
                md5: md5,
                refineBoundaries: doRefine,
                runPhaseSlide: doRefine,
                cache: frameCache,
                context: context,
                progressRange: sliceLo...sliceHi
            )
                    if result == nil || cand.data.count < result!.data.count {
                        result = cand
                    }
                }
            }

            if doRefine, let currentResult = result {
                try context.checkCancelled()
                context.report(fraction: 0.90, stage: "Refining", force: true)
                if config.subset && !isLongStream, let plan = shortSubsetPlan(
                    audio: audio, config: config, byteLimit: currentResult.data.count
                ) {
                    _ = try encodeFramesList(
                        audio: audio, plan: plan, isVariable: true,
                        config: config, cache: frameCache, context: context
                    )
                }

                // A discarded split, merge or fixed plan may contain the best frames for
                // part of the signal, and small boundary moves can still pay off. Search
                // both, then recompute using the actual payloads of all finalists.
                try refineFraming(
                    audio: audio, config: config, currentPlan: currentResult.plan,
                    cache: frameCache, context: context, progressRange: 0.90...0.93
                )
                let edges = frameCache.edges(includeScreening: false)
                if let plan = bestCachedPlan(
                    audio: audio, config: config, edges: edges, sizes: edges.map { $0.actual! },
                    byteLimit: currentResult.data.count
                ) {
                    let fixed = isFixedCompatible(plan: plan)
                    let candidate = try encodePlan(
                        audio: audio, plan: plan, isVariable: !fixed,
                        fixedBlockSize: fixed ? plan[0].length : nil, config: config,
                        md5: md5, refineBoundaries: false, cache: frameCache,
                        context: context, progressRange: 0.93...0.96
                    )
                    if candidate.data.count < result!.data.count { result = candidate }
                }
            }
        }

        var finalResult = result!

        // Spend the deepest second-pass scalar+wide-beam search on selected frames for short archival files.
        // Multi-minute streams skip this second full pass (preserving Accelerate/AMX speed).
        if !isLongStream && config.profile == .ultra && config.mlMode != .off && config.maxLPCOrder > 0 &&
            finalResult.plan.contains(where: { $0.length >= 128 }) {
            try context.checkCancelled()
            var finalConfig = config
            finalConfig.refineFinalModels = true
            let candidate = try encodePlan(
                audio: audio, plan: finalResult.plan, isVariable: finalResult.stats.usedVariableBlockSize,
                fixedBlockSize: finalResult.stats.usedVariableBlockSize ? nil : finalResult.stats.maxBlockSize,
                config: finalConfig, md5: md5, refineBoundaries: false, cache: frameCache,
                context: context, progressRange: 0.96...0.99
            )
            if candidate.data.count < finalResult.data.count { finalResult = candidate }
        }
        context.report(fraction: 1.0, stage: "Done", force: true)
        return attachMetadataBlocksIfNeeded((finalResult.data, finalResult.stats), metadataBlocks: preservableMetadata)
    }

    /// Re-encodes an existing FLAC byte stream directly through `swift-flac` (FLAC -> FLAC),
    /// verifying source CRC-8/CRC-16/MD5 and defaulting to maximum compression (`.ultra`).
    public static func reencode(
        flacData: Data,
        config: EncoderConfig = EncoderConfig(),
        preserveMetadata: Bool = false,
        verifySourceMD5: Bool = true
    ) throws -> (data: Data, stats: EncodeStats, decoded: FLACDecodedStream) {
        let decoded = try FLACDecoder.decode(data: flacData, verifyMD5: verifySourceMD5)
        let blocks = preserveMetadata ? decoded.metadataBlocks : []
        let (encoded, stats) = encode(audio: decoded.audio, config: config, metadataBlocks: blocks)
        return (encoded, stats, decoded)
    }

    /// Re-encodes an existing FLAC file URL directly through `swift-flac` (FLAC -> FLAC).
    public static func reencode(
        flacURL: URL,
        config: EncoderConfig = EncoderConfig(),
        preserveMetadata: Bool = false,
        verifySourceMD5: Bool = true
    ) throws -> (data: Data, stats: EncodeStats, decoded: FLACDecodedStream) {
        let data = try Data(contentsOf: flacURL)
        return try reencode(
            flacData: data,
            config: config,
            preserveMetadata: preserveMetadata,
            verifySourceMD5: verifySourceMD5
        )
    }

    private static func attachMetadataBlocksIfNeeded(
        _ result: (data: Data, stats: EncodeStats),
        metadataBlocks: [FLACMetadataBlock]
    ) -> (data: Data, stats: EncodeStats) {
        guard !metadataBlocks.isEmpty, result.data.count >= 42 else { return result }
        var extraBytes: [UInt8] = []
        for (idx, block) in metadataBlocks.enumerated() {
            guard block.payload.count <= 0xFFFFFF else { continue }
            let isLast: UInt8 = (idx == metadataBlocks.count - 1) ? 0x80 : 0x00
            extraBytes.append(isLast | (block.type & 0x7F))
            let len = block.payload.count
            extraBytes.append(UInt8((len >> 16) & 0xFF))
            extraBytes.append(UInt8((len >> 8) & 0xFF))
            extraBytes.append(UInt8(len & 0xFF))
            extraBytes.append(contentsOf: block.payload)
        }
        guard !extraBytes.isEmpty else { return result }
        var out = Data(capacity: result.data.count + extraBytes.count)
        var header = [UInt8](result.data.prefix(42))
        // Clear isLast bit on STREAMINFO because extra metadata blocks follow.
        header[4] &= 0x7F
        out.append(contentsOf: header)
        out.append(contentsOf: extraBytes)
        out.append(result.data.dropFirst(42))
        let s = result.stats
        let updatedStats = EncodeStats(
            inputBytes: s.inputBytes,
            outputBytes: out.count,
            frameCount: s.frameCount,
            minBlockSize: s.minBlockSize,
            maxBlockSize: s.maxBlockSize,
            usedVariableBlockSize: s.usedVariableBlockSize,
            channelAssignmentCounts: s.channelAssignmentCounts,
            subframeTypeCounts: s.subframeTypeCounts
        )
        return (out, updatedStats)
    }

    private static func makeFixedPlan(totalSamples: Int, blockSize: Int) -> [FramePlan] {
        var plan: [FramePlan] = []
        plan.reserveCapacity((totalSamples + blockSize - 1) / blockSize)
        var pos = 0
        while pos < totalSamples {
            let len = min(blockSize, totalSamples - pos)
            plan.append(FramePlan(start: pos, length: len))
            pos += len
        }
        return plan
    }

    private static func isFixedCompatible(plan: [FramePlan]) -> Bool {
        guard let first = plan.first else { return true }
        if plan.count == 1 { return true }
        for i in 0..<(plan.count - 1) {
            if plan[i].length != first.length { return false }
        }
        return plan.last!.length <= first.length
    }

    /// Subset blocks cannot normally be cut at individual short plateaus.
    /// Try multiple partition widths and phases on an eight-sample grid.
    /// Score with fixed predictors only, then fully encode the proposed path.
    private static func shortSubsetPlan(
        audio: AudioBuffer, config: EncoderConfig, byteLimit: Int
    ) -> [FramePlan]? {
        let n = audio.frameCount
        guard audio.bitsPerSample >= 16,
              localBoundaries(audio: audio).count >= max(8, n / 128) else { return nil }
        let lengths = [192, 200, 208, 216, 224, 232, 240, 248, 256, 272, 288, 304, 320,
                       352, 384, 416, 448, 480, 512, 576, 640, 768, 1024]
        let step = 8
        let count = (n + step - 1) / step
        var fixedOnly = config
        fixedOnly.maxLPCOrder = 0
        let screening = fixedOnly
        var cost = [Int](repeating: Int.max / 4, count: count + 1)
        var next = [Int](repeating: -1, count: count)
        cost[count] = 0

        // Process backwards in batches so the edge table has bounded size
        // even on long files. Only the costs and backpointers span the file.
        let batch = 1024
        for high in stride(from: count, to: 0, by: -batch) {
            let low = max(0, high - batch)
            let box = LockedEdgeCosts(count: high - low)
            DispatchQueue.concurrentPerform(iterations: high - low) { row in
                let start = (low + row) * step
                var scores = [Int]()
                for length in lengths {
                    let size = min(length, n - start)
                    scores.append(encodeFrameBytesFast(
                        audio: audio, start: start, length: size, frameOrSampleNumber: UInt64(start),
                        isVariable: true, config: screening, cache: nil
                    ))
                    if start + size == n { break }
                }
                box.set(row, value: scores)
            }
            let rows = box.snapshot()
            for row in rows.indices.reversed() {
                let i = low + row
                for (k, bytes) in rows[row].enumerated() {
                    let end = min(count, i + lengths[k] / step)
                    if bytes + cost[end] < cost[i] {
                        cost[i] = bytes + cost[end]
                        next[i] = end
                    }
                }
            }
        }
        guard cost[0] + 42 < byteLimit + byteLimit / 50 else { return nil }
        var plan = [FramePlan]()
        var i = 0
        while i < count {
            let j = next[i]
            guard j > i else { return nil }
            plan.append(FramePlan(start: i * step, length: min(n, j * step) - i * step))
            i = j
        }
        return plan
    }

    /// Shortest path over candidate subframes, given in path order. Arc costs use sample numbers
    /// even for former fixed frames. Keep the original fixed streams eligible
    /// separately, because their frame numbers may have shorter encodings.
    private static func bestCachedPlan(
        audio: AudioBuffer, config: EncoderConfig, edges: [FrameEdge], sizes: [Int], byteLimit: Int
    ) -> [FramePlan]? {
        let total = audio.frameCount
        let minimum = config.minimumBlockSize
        let maximum = config.blockSizeLimit(sampleRate: audio.sampleRate)
        var costs = [0: 42] // magic + STREAMINFO, before optional metadata
        var predecessor = [Int: FramePlan]()
        for (i, payloadSize) in sizes.enumerated() {
            let edge = edges[i].plan
            let end = edge.start + edge.length
            guard let prefix = costs[edge.start], edge.length <= maximum,
                  edge.length >= minimum || end == total else { continue }
            let header = frameHeaderSize(blockSize: edge.length, sampleRate: audio.sampleRate,
                                         frameOrSampleNumber: UInt64(edge.start), subset: config.subset)
            let bytes = prefix + header + payloadSize + 2
            if bytes < (costs[end] ?? Int.max) {
                costs[end] = bytes
                predecessor[end] = edge
            }
        }
        guard let size = costs[total] else { return nil }
        var path = [FramePlan]()
        var end = total
        while end > 0 {
            guard let edge = predecessor[end] else { return nil }
            path.append(edge)
            end = edge.start
        }
        path.reverse()
        if isFixedCompatible(plan: path) {
            var fixedSize = size
            for (i, frame) in path.enumerated() {
                fixedSize += utf8Length(UInt64(i)) - utf8Length(UInt64(frame.start))
            }
            return fixedSize < byteLimit ? path : nil
        }
        return size < byteLimit ? path : nil
    }

    /// Encodes more candidate frames around the best cached plan for `bestCachedPlan` to choose from.
    ///
    /// Encoding a frame takes about a hundred times longer than screening it. So each round finds
    /// the shortest path over actual sizes where known and corrected estimates elsewhere, then
    /// encodes the frames on that path that were only estimated. In between, frames with moved
    /// boundaries are screened around the path, first in coarse and then in fine steps. Long
    /// streams move one end of a frame at a time, in two rounds per step size, which finds about
    /// three quarters of the savings in less than half the time.
    private static func refineFraming(
        audio: AudioBuffer, config: EncoderConfig, currentPlan: [FramePlan],
        cache: FrameEncodingCache, context: EncodeContext, progressRange: ClosedRange<Double>
    ) throws {
        let isLongStream = config.longStreamMode
        let schedule = [[256, 512, 1024, 2048], [64, 128, 256, 512], [16, 32, 64, 128], [4, 8, 16, 32], [1, 2, 3]]
            .flatMap { isLongStream ? [$0, $0] : [$0] } + [[]]
        let span = progressRange.upperBound - progressRange.lowerBound
        for (stage, steps) in schedule.enumerated() {
            context.report(
                fraction: progressRange.lowerBound + span * Double(stage) / Double(schedule.count),
                stage: "Refining", force: true
            )
            var edges = cache.edges(includeScreening: true)
            var path: [FramePlan] = []
            for _ in 0..<(steps.isEmpty ? 4 : 2) {
                try context.checkCancelled()
                guard let candidate = bestCachedPlan(
                    audio: audio, config: config, edges: edges, sizes: estimatedSizes(edges), byteLimit: Int.max
                ) else { return }
                path = candidate
                let missing = path.filter { cache.getOptimalPayloadBytes($0) == nil }
                if missing.isEmpty { break }
                _ = try encodeFramesList(
                    audio: audio, plan: missing, isVariable: true, config: config, cache: cache, context: context
                )
                for i in edges.indices where edges[i].actual == nil {
                    edges[i].actual = cache.getOptimalPayloadBytes(edges[i].plan)
                }
            }

            let known = edges.filter { $0.actual != nil }
            let best = bestCachedPlan(
                audio: audio, config: config, edges: known, sizes: known.map { $0.actual! }, byteLimit: Int.max
            ) ?? []
            cache.releasePayloads(keeping: Set(currentPlan + best))

            let moved = movedFrames(around: path, steps: steps, bothEnds: !isLongStream, audio: audio, config: config)
                .filter { cache.getFastPayloadBytes($0) == nil }
            DispatchQueue.concurrentPerform(iterations: moved.count) { i in
                if context.isCancelled() { return }
                _ = encodeFrameBytesFast(
                    audio: audio, start: moved[i].start, length: moved[i].length,
                    frameOrSampleNumber: UInt64(moved[i].start), isVariable: true, config: config, cache: cache
                )
            }
        }
    }

    /// Legal frames that replace one frame of `path`, or join two, with one end or (if `bothEnds`)
    /// both ends moved by a step.
    private static func movedFrames(
        around path: [FramePlan], steps: [Int], bothEnds: Bool, audio: AudioBuffer, config: EncoderConfig
    ) -> [FramePlan] {
        guard !steps.isEmpty else { return [] }
        let total = audio.frameCount
        let limit = config.blockSizeLimit(sampleRate: audio.sampleRate)
        let shifts = [0] + steps.flatMap { [-$0, $0] }
        let cuts = [0] + path.map { $0.start + $0.length }
        func moves(of cut: Int) -> [Int] { cut == 0 || cut == total ? [cut] : shifts.map { cut + $0 } }
        var frames = Set<FramePlan>()
        for i in cuts.indices {
            for j in (i + 1)..<(i + 3) where j < cuts.count {
                for start in moves(of: cuts[i]) where start >= 0 {
                    for end in moves(of: cuts[j]) where end <= total && (bothEnds || start == cuts[i] || end == cuts[j]) {
                        let length = end - start
                        if length <= limit && length >= (end == total ? 16 : config.minimumBlockSize) {
                            frames.insert(FramePlan(start: start, length: length))
                        }
                    }
                }
            }
        }
        return Array(frames)
    }

    /// Actual sizes where known. Elsewhere, the screened size times the actual/screened ratio of
    /// encoded frames of similar length, corrected by those covering nearly the same samples.
    private static func estimatedSizes(_ edges: [FrameEdge]) -> [Int] {
        @Sendable func bucket(_ length: Int) -> Int { Int.bitWidth - (length - 1).leadingZeroBitCount }
        var actualSum = [Double](repeating: 0, count: 17)
        var fastSum = actualSum
        for edge in edges {
            guard let actual = edge.actual, let fast = edge.fast else { continue }
            actualSum[bucket(edge.plan.length)] += Double(actual)
            fastSum[bucket(edge.plan.length)] += Double(fast)
        }
        let allFast = fastSum.reduce(0, +)
        let mean = allFast > 0 ? actualSum.reduce(0, +) / allFast : 1
        let ratios = zip(actualSum, fastSum).map { $1 > 0 ? $0 / $1 : mean }
        let known = edges.compactMap { edge -> (start: Int, end: Int, error: Double)? in
            guard let actual = edge.actual, let fast = edge.fast, fast > 0 else { return nil }
            return (edge.plan.start, edge.plan.start + edge.plan.length,
                    Double(actual) / Double(fast) - ratios[bucket(edge.plan.length)])
        }

        let chunk = 1024
        let slices = LockedTrialSlices<Int>(count: (edges.count + chunk - 1) / chunk)
        DispatchQueue.concurrentPerform(iterations: (edges.count + chunk - 1) / chunk) { c in
            slices.set(c, edges[(c * chunk)..<min(edges.count, (c + 1) * chunk)].map { edge in
                if let actual = edge.actual { return actual }
                let start = edge.plan.start
                let length = edge.plan.length
                // Only frames sharing more than half of their joint span count, so no start can
                // be further away than the length.
                var low = 0
                var high = known.count
                while low < high {
                    let middle = (low + high) / 2
                    if known[middle].start < start - length { low = middle + 1 } else { high = middle }
                }
                var sum = 0.0
                var weight = 0.01
                while low < known.count, known[low].start < start + length {
                    let other = known[low]
                    low += 1
                    let shared = min(start + length, other.end) - max(start, other.start)
                    let joint = max(start + length, other.end) - min(start, other.start)
                    guard 2 * shared > joint else { continue }
                    let overlap = Double(shared) / Double(joint)
                    let w = pow(overlap, 8)
                    sum += w * other.error
                    weight += w
                }
                let ratio = ratios[bucket(length)] + sum / weight
                return Int((Double(edge.fast!) * ratio).rounded())
            })
        }
        return slices.flatten()
    }

    private final class LockedIntArray: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int]
        init(count: Int) { self.values = [Int](repeating: 0, count: count) }
        func set(_ i: Int, _ val: Int) { lock.lock(); values[i] = val; lock.unlock() }
        func sum() -> Int { lock.lock(); defer { lock.unlock() }; return values.reduce(0, +) }
    }

    private final class LockedPlanSlices: @unchecked Sendable {
        private let lock = NSLock()
        private var slices: [[FramePlan]]
        init(count: Int) { self.slices = [[FramePlan]](repeating: [], count: count) }
        func set(_ i: Int, _ val: [FramePlan]) { lock.lock(); slices[i] = val; lock.unlock() }
        func flatten() -> [FramePlan] {
            lock.lock()
            defer { lock.unlock() }
            var out: [FramePlan] = []
            for s in slices { out.append(contentsOf: s) }
            return out
        }
    }

    private final class LockedBoolArray: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Bool]
        init(count: Int) { self.values = [Bool](repeating: false, count: count) }
        func set(_ i: Int, _ val: Bool) { lock.lock(); values[i] = val; lock.unlock() }
        func snapshot() -> [Bool] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() -> Int {
            lock.lock()
            count += 1
            let v = count
            lock.unlock()
            return v
        }
    }

    private static func estimatePlanBytes(
        audio: AudioBuffer,
        plan: [FramePlan],
        isVariable: Bool,
        config: EncoderConfig,
        cache: FrameEncodingCache,
        context: EncodeContext
    ) throws -> Int {
        let count = plan.count
        guard count > 0 else { return 42 }
        if count == 1 {
            try context.checkCancelled()
            let f = plan[0]
            let num = isVariable ? UInt64(f.start) : 0
            return 42 + encodeFrameBytesFast(
                audio: audio, start: f.start, length: f.length,
                frameOrSampleNumber: num, isVariable: isVariable, config: config, cache: cache
            )
        }
        // Chunk work across workers so per-frame cache hits don't contend on a single sum lock.
        let workerCount = min(count, max(1, ProcessInfo.processInfo.activeProcessorCount * 2))
        let chunkSize = (count + workerCount - 1) / workerCount
        let sums = LockedIntArray(count: workerCount)
        DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
            let lo = worker * chunkSize
            let hi = min(count, lo + chunkSize)
            guard lo < hi else { return }
            var localSum = 0
            for idx in lo..<hi {
                if context.isCancelled() { return }
                let frame = plan[idx]
                let num = isVariable ? UInt64(frame.start) : UInt64(idx)
                localSum += encodeFrameBytesFast(
                    audio: audio,
                    start: frame.start,
                    length: frame.length,
                    frameOrSampleNumber: num,
                    isVariable: isVariable,
                    config: config,
                    cache: cache
                )
            }
            sums.set(worker, localSum)
        }
        try context.checkCancelled()
        return 42 + sums.sum()
    }

    /// Detects maximal exact constant runs of length >= `minRun` across all channels.
    private static func detectConstantRuns(audio: AudioBuffer, minRun: Int = 32) -> [(start: Int, end: Int)] {
        let total = audio.frameCount
        guard total >= minRun else { return [] }
        let chCount = audio.channelCount
        var runs: [(start: Int, end: Int)] = []
        var i = 0
        while i < total {
            var j = i + 1
            while j < total {
                var same = true
                for ch in 0..<chCount {
                    if audio.channels[ch][j] != audio.channels[ch][i] {
                        same = false
                        break
                    }
                }
                if !same { break }
                j += 1
            }
            if j - i >= minRun {
                runs.append((i, j))
            }
            i = j
        }
        return runs
    }

    /// Short plateaus can hide wasted bits in neighboring samples, even
    /// when just one channel clips. Keep both ends as alternatives and let
    /// frame costs decide whether the extra header is worthwhile.
    private static func localBoundaries(audio: AudioBuffer) -> Set<Int> {
        var boundaries = Set<Int>()
        let count = audio.frameCount
        func addRun(_ start: Int, _ end: Int) {
            if end - start >= 16 {
                if start >= 16 { boundaries.insert(start) }
                if end >= 16 && end < count { boundaries.insert(end) }
            }
        }
        let masks: [Int32] = audio.bitsPerSample >= 24 ? [15, 63, 255] : (audio.bitsPerSample > 8 ? [15] : [])
        for channel in audio.channels {
            var flat = 0
            for i in 1..<count {
                if channel[i] != channel[i - 1] {
                    addRun(flat, i)
                    flat = i
                }
            }
            addRun(flat, count)

            for mask in masks {
                var aligned = (channel[0] & mask) == 0 ? 0 : 1
                for i in 1..<count {
                    if (channel[i] & mask) != 0 {
                        addRun(aligned, i)
                        aligned = i + 1
                    }
                }
                addRun(aligned, count)
            }
        }
        return boundaries
    }

    /// Detects sharp acoustic onsets / transients using short-window 2nd-difference innovation spikes.
    /// Aligning frame boundaries to onsets prevents attacks from polluting adjacent stationary LPC blocks.
    private static func detectOnsets(audio: AudioBuffer, maxCount: Int) -> [Int] {
        let total = audio.frameCount
        let hop = 32
        guard total >= hop * 8, maxCount > 0 else { return [] }
        let numHops = total / hop
        var energy = [Double](repeating: 0.0, count: numHops)
        let chCount = audio.channelCount

        for h in 0..<numHops {
            let lo = max(2, h * hop)
            let hi = min(total, (h + 1) * hop)
            var sum = 0.0
            for ch in 0..<chCount {
                let c = audio.channels[ch]
                var i = lo
                while i < hi {
                    let d2 = Double(Int64(c[i]) - 2 * Int64(c[i - 1]) + Int64(c[i - 2]))
                    sum += abs(d2)
                    i += 1
                }
            }
            energy[h] = sum / Double(max(1, (hi - lo) * chCount))
        }

        // Compute spikes where innovation energy jumps sharply over the preceding 4-hop average.
        var peaks: [(pos: Int, ratio: Double)] = []
        for h in 4..<(numHops - 1) {
            let prev = (energy[h - 4] + energy[h - 3] + energy[h - 2] + energy[h - 1]) * 0.25
            let cur = energy[h]
            if cur > 16.0 && cur > (prev + 4.0) * 5.0 && cur >= energy[h - 1] && cur >= energy[h + 1] {
                // Refine onset within [h*hop - hop/2 ..< (h+1)*hop] to the exact first large jump.
                let searchLo = max(16, h * hop - hop / 2)
                let searchHi = min(total - 16, (h + 1) * hop)
                var bestPos = h * hop
                let threshold = max(cur * 0.35, prev * 2.5 + 8.0)
                for i in searchLo..<searchHi {
                    var stepE = 0.0
                    for ch in 0..<chCount {
                        let c = audio.channels[ch]
                        stepE += abs(Double(Int64(c[i]) - 2 * Int64(c[i - 1]) + Int64(c[i - 2])))
                    }
                    if stepE / Double(chCount) >= threshold {
                        bestPos = i
                        break
                    }
                }
                peaks.append((bestPos, cur / max(1.0, prev)))
            }
        }

        // Keep strongest well-separated peaks (minimum 256 samples apart).
        peaks.sort { $0.ratio > $1.ratio }
        var chosen: [Int] = []
        for p in peaks {
            if chosen.count >= maxCount { break }
            if chosen.allSatisfy({ abs($0 - p.pos) >= 256 }) {
                chosen.append(p.pos)
            }
        }
        return chosen.sorted()
    }

    /// A spike in fourth differences can expose a discontinuity even if
    /// overall volume hardly changes. Backtracks from the centered 4th-diff peak
    /// (`6 * x[i-2]`) to the first jumping sample so attacks don't leak into the previous frame.
    private static func detectDiscontinuities(audio: AudioBuffer, limit: Int) -> [Int] {
        let window = 64
        var history = [Int64](repeating: 0, count: window)
        var sum: Int64 = 0
        var last = -window
        var peaks: [(position: Int, score: Double)] = []
        let chCount = audio.channelCount

        for i in 4..<audio.frameCount {
            var magnitude: Int64 = 0
            for channel in audio.channels {
                let even = Int64(channel[i]) + 6 * Int64(channel[i - 2]) + Int64(channel[i - 4])
                let odd = 4 * (Int64(channel[i - 1]) + Int64(channel[i - 3]))
                magnitude += abs(even - odd)
            }
            let baseline = sum + Int64(window * chCount)
            if i - last >= window && i >= window + 4 && magnitude * Int64(window) > 10 * baseline {
                // Localize the exact start of the discontinuity within [i-3 ... i].
                let localAvgD2 = Double(baseline) / Double(max(1, window * 4))
                let jumpThresh = max(16.0, localAvgD2 * 3.5)
                var exactPos = i
                let lo = max(2, i - 3)
                for k in lo...i {
                    var d2: Int64 = 0
                    for channel in audio.channels {
                        d2 += abs(Int64(channel[k]) - 2 * Int64(channel[k - 1]) + Int64(channel[k - 2]))
                    }
                    if Double(d2) >= jumpThresh {
                        exactPos = k
                        break
                    }
                }
                peaks.append((exactPos, Double(magnitude) / Double(baseline)))
                last = i
            }
            let index = i % window
            sum += magnitude - history[index]
            history[index] = magnitude
        }
        return peaks.sorted { $0.score > $1.score }.prefix(limit).map(\.position)
    }

    /// Optimal variable-blocksize segmentation via dynamic programming over a combined grid +
    /// exact constant-run + onset + spectral change-point + partition-aligned node graph.
    private static func computeVariableBlockSizePlan(
        audio: AudioBuffer,
        config: EncoderConfig,
        cache: FrameEncodingCache,
        context: EncodeContext,
        progressRange: ClosedRange<Double> = 0.2...0.5
    ) throws -> [FramePlan] {
        let total = audio.frameCount
        let isLongStream = total > 500_000
        let blockLimit = config.blockSizeLimit(sampleRate: audio.sampleRate)
        let minimum = config.minimumBlockSize
        let grid: Int
        if total > 2_000_000 {
            let targetGrid: Int
            switch config.profile {
            case .fast: targetGrid = 2048
            case .balanced: targetGrid = 1024
            case .max, .ultra: targetGrid = 512
            }
            grid = min(blockLimit / 2, max(config.gridSize, targetGrid))
        } else if total > 500_000 {
            let targetGrid = (config.profile == .max || config.profile == .ultra) ? 512 : 1024
            grid = min(blockLimit / 2, max(config.gridSize, targetGrid))
        } else {
            grid = max(256, min(config.gridSize, 1024))
        }

        let allowedLengths: [Int]
        if total > 2_000_000 {
            switch config.profile {
            case .fast:
                allowedLengths = [2048, 4096, 8192]
            case .balanced:
                allowedLengths = config.subset ? [1024, 2048, 3072, 4096, 4608] : [1024, 2048, 3072, 4096, 6144, 8192, 16384]
            case .max, .ultra:
                allowedLengths = config.subset
                    ? [256, 512, 768, 1024, 1280, 1536, 1792, 2048, 2304, 2560, 3072, 3584, 3840, 4096, 4608, 8192, 16384]
                    : [256, 384, 512, 640, 768, 896, 1024, 1280, 1536, 1792, 2048, 2304, 2560, 2816, 3072, 3328, 3584, 3840, 4096, 4608, 5120, 6144, 8192, 12288, 16384, 24576, 32768, 49152, 61440]
            }
        } else {
            switch config.profile {
            case .fast:
                allowedLengths = [1024, 2048, 4096, 8192]
            case .balanced:
                allowedLengths = [512, 1024, 2048, 3072, 4096, 8192, 16384]
            case .max:
                allowedLengths = [256, 512, 768, 1024, 1280, 1536, 1792, 2048, 2304, 2560, 3072, 3584, 3840, 4096, 4608, 5120, 6144, 8192, 12288, 16384, 32768, 49152, 61440]
            case .ultra:
                allowedLengths = [256, 384, 512, 640, 768, 896, 1024, 1280, 1536, 1792, 2048, 2304, 2560, 2816, 3072, 3328, 3584, 3840, 4096, 4608, 5120, 6144, 8192, 12288, 16384, 24576, 32768, 49152, 61440, 65280]
            }
        }

        try context.checkCancelled()

        // 1. Detect exact constant runs, acoustic onsets, discontinuities, and spectral/stereo change points.
        let constRuns = detectConstantRuns(audio: audio, minRun: max(32, minimum))
        var constJumpMap: [Int: Int] = [:] // start -> end
        var specialNodeSet = Set<Int>()
        for run in constRuns {
            var cur = run.start
            while cur < run.end {
                let step = min(blockLimit, run.end - cur)
                let nxt = cur + step
                if step >= minimum || nxt == total {
                    constJumpMap[cur] = nxt
                    specialNodeSet.insert(cur)
                    specialNodeSet.insert(nxt)
                }
                cur = nxt
            }
        }

        if config.profile == .max || config.profile == .ultra {
            // Scale structural onset, spectral, and O(1) prefix-sum GLR budgets proportionally
            // on multi-minute tracks instead of starving a 3-minute song with a 64-onset cap.
            let maxOnsets = isLongStream
                ? min(1536, max(64, total / 8192))
                : min(64, max(16, total / 2048))
            let maxSpectral = isLongStream
                ? min(768, max(32, total / 16384))
                : min(32, maxOnsets)
            let maxGLR = isLongStream
                ? min(2048, max(128, total / 4096))
                : min(96, max(24, total / 1536))
            var detected = detectOnsets(audio: audio, maxCount: maxOnsets)
            detected.append(contentsOf: detectDiscontinuities(audio: audio, limit: maxOnsets))
            var glrAnchors: [Int] = []
            if config.mlMode != .off {
                detected.append(contentsOf: MLOptimizer.detectSpectralChangePoints(
                    audio: audio, maxCount: maxSpectral, accelMode: config.acceleration
                ))
                glrAnchors = MLOptimizer.detectGLRChangePoints(
                    audio: audio, maxCount: maxGLR, minSpacing: isLongStream ? 512 : 256
                )
                detected.append(contentsOf: glrAnchors)
            }
            for rawOnset in detected {
                // On long streams, snap non-constant onset nodes to 32-sample multiples (~0.7 ms @ 44.1 kHz)
                // so acoustic attacks stay tightly localized while preserving Rice partition divisibility.
                let onset = isLongStream ? ((rawOnset + 16) & ~31) : rawOnset
                if onset >= minimum && (total - onset) >= 16 &&
                    !(onset - 15...onset + 15).contains(where: specialNodeSet.contains) {
                    specialNodeSet.insert(onset)
                }
            }

            // Phase-locked power-of-2 partner nodes for top GLR anchors:
            // lets dynamic frames starting at exact non-grid transitions retain high trailingZeroBitCount!
            if config.profile == .ultra && !glrAnchors.isEmpty {
                let partnerLengths = isLongStream ? [1024, 2048, 4096] : [512, 1024, 2048, 4096]
                for anchor in glrAnchors {
                    let a = isLongStream ? ((anchor + 16) & ~31) : anchor
                    for len in partnerLengths where len <= blockLimit {
                        let target = a + len
                        if target >= minimum && (total - target) >= 16 &&
                            !(target - 15...target + 15).contains(where: specialNodeSet.contains) {
                            specialNodeSet.insert(target)
                        }
                    }
                }
            }

            // Partition-aware alignment nodes between consecutive structural boundaries:
            // If a span [a, b] has poor power-of-2 divisibility (restricting Rice partitioning),
            // insert aligned split nodes so DP can pair a power-of-2-aligned main body with a short stub!
            var anchors = Array(specialNodeSet)
            anchors.append(0)
            anchors.append(total)
            anchors = Array(Set(anchors)).sorted()
            var alignedNodes: [Int] = []
            for k in 0..<(anchors.count - 1) {
                let a = anchors[k]
                let b = anchors[k + 1]
                let dist = b - a
                if dist >= max(512, minimum * 2) && dist.trailingZeroBitCount < 6 {
                    let align = (dist >= 4096) ? 1024 : (dist >= 1024 ? 256 : 128)
                    let alignedLen = min(blockLimit, ((dist - minimum) / align) * align)
                    if alignedLen >= minimum && (dist - alignedLen) >= minimum {
                        alignedNodes.append(a + alignedLen)
                        alignedNodes.append(b - alignedLen)
                    }
                }
            }
            for node in alignedNodes {
                if node >= minimum && (total - node) >= 16 &&
                    !(node - 15...node + 15).contains(where: specialNodeSet.contains) {
                    specialNodeSet.insert(node)
                }
            }
        }

        // 2. Build a connected path of coarse nodes, respecting the minimum size.
        var rawNodes = specialNodeSet
        rawNodes.insert(0)
        rawNodes.insert(total)
        var gp = 0
        while gp < total {
            if !(gp - 15...gp + 15).contains(where: specialNodeSet.contains) && (total - gp >= 16) {
                rawNodes.insert(gp)
            }
            gp += grid
        }
        let sortedRaw = rawNodes.sorted()
        var mutablePositions: [Int] = []
        mutablePositions.reserveCapacity(sortedRaw.count)
        for pos in sortedRaw {
            if pos != 0 && pos != total && (total - pos) < 16 { continue }
            if let last = mutablePositions.last, pos != total, (pos - last) < minimum { continue }
            mutablePositions.append(pos)
        }
        if mutablePositions.last != total {
            mutablePositions.append(total)
        }

        // Nearby channel transitions can be only a few samples apart.
        // Preserve all of them as alternative cuts, never as short frames.
        // Retain the coarse path so local cuts cannot disconnect the graph.
        let coarse = Set(mutablePositions)
        let local = !isLongStream && !config.subset && (config.profile == .max || config.profile == .ultra)
            ? localBoundaries(audio: audio).subtracting(coarse) : []
        let positions = local.isEmpty ? mutablePositions : coarse.union(local).sorted()
        let posCount = positions.count

        var posToIdx = [Int: Int](minimumCapacity: posCount)
        for (i, pos) in positions.enumerated() {
            posToIdx[pos] = i
        }
        let specialSorted = specialNodeSet.filter { coarse.contains($0) }.sorted()

        // 3. Build candidate DP edges from each node.
        var mutableEdges = [[(endIdx: Int, len: Int)]](repeating: [], count: max(0, posCount - 1))
        var nextSpecialPtr = 0
        for idx in 0..<(posCount - 1) {
            let start = positions[idx]
            let remaining = total - start
            var seenEnds = Set<Int>()
            var candidates: [(endIdx: Int, len: Int)] = []

            func addEdge(endIdx: Int) {
                guard endIdx > idx && endIdx < posCount else { return }
                let len = positions[endIdx] - start
                guard len >= minimum || endIdx == posCount - 1 else { return }
                guard len <= blockLimit else { return }
                if seenEnds.insert(endIdx).inserted {
                    candidates.append((endIdx, len))
                }
            }

            // Bound work at dense transitions. Local cuts need only short
            // connections to neighboring runs and the next coarse grid point.
            if !local.isEmpty {
                var reachedCoarse = false
                var added = 0
                for j in (idx + 1)..<posCount {
                    let distance = positions[j] - start
                    if distance > blockLimit { break }
                    if distance < 16 && j != posCount - 1 { continue }
                    if coarse.contains(positions[j]) && !reachedCoarse {
                        addEdge(endIdx: j)
                        reachedCoarse = true
                    }
                    if added < 12 && distance <= max(512, grid) {
                        addEdge(endIdx: j)
                        added += 1
                    } else if reachedCoarse {
                        break
                    }
                }
                if local.contains(start) {
                    mutableEdges[idx] = candidates
                    continue
                }
            }

            // Direct exact constant-run jump (one frame per chunk).
            if let constEnd = constJumpMap[start], let endIdx = posToIdx[constEnd] {
                addEdge(endIdx: endIdx)
            }

            // Standard well-factored lengths starting at `start`.
            // On multi-minute streams, keep full dense musical lengths up to 4608 at EVERY grid/special node
            // and only stride long blocks (>= 5120) so beats & stereo switches never get skipped.
            let isSpecialStart = specialNodeSet.contains(start)
            for len in allowedLengths where len <= remaining {
                if isLongStream && !isSpecialStart {
                    let requiredStride: Int
                    if len <= 4608 {
                        requiredStride = grid
                    } else if len <= 8192 {
                        requiredStride = max(grid, 1024)
                    } else if len <= 16384 {
                        requiredStride = max(grid, 2048)
                    } else {
                        requiredStride = max(grid, 4096)
                    }
                    if start % requiredStride != 0 { continue }
                }
                if coarse.contains(start + len), let endIdx = posToIdx[start + len] {
                    addEdge(endIdx: endIdx)
                }
            }

            // Always allow stepping to the immediate next node (handles non-grid transitions cleanly).
            addEdge(endIdx: idx + 1)

            // Connect to the next 4 special (constant/onset/aligned) nodes within min(49152, blockLimit).
            while nextSpecialPtr < specialSorted.count && specialSorted[nextSpecialPtr] <= start {
                nextSpecialPtr += 1
            }
            var sp = nextSpecialPtr
            var addedSpecial = 0
            while sp < specialSorted.count && addedSpecial < 4 {
                let target = specialSorted[sp]
                let dist = target - start
                if dist > min(49152, blockLimit) { break }
                if dist >= 16, let endIdx = posToIdx[target] {
                    addEdge(endIdx: endIdx)
                    addedSpecial += 1
                }
                sp += 1
            }

            // If `start` is itself a special (non-grid) node, connect forward to upcoming grid multiples
            // so the stream re-synchronizes to well-factored grid positions after an onset/silence!
            if start % grid != 0 {
                let nextGrid = ((start / grid) + 1) * grid
                for mult in [0, 1, 2, 4, 8, 16] {
                    let target = nextGrid + mult * grid
                    if target - start > 32768 { break }
                    if let endIdx = posToIdx[target] {
                        addEdge(endIdx: endIdx)
                    }
                }
            }

            // Direct jump to end for short tails or single-frame files.
            if remaining <= min(32768, blockLimit) || constJumpMap[start] == total {
                addEdge(endIdx: posCount - 1)
            }

            mutableEdges[idx] = candidates
        }
        let edgesByPos = mutableEdges

        // 4. Score all edges in parallel (with fast payload cache), then solve exact O(E) backward DP.
        let dpRowCount = max(0, posCount - 1)
        let costBox = LockedEdgeCosts(count: dpRowCount)
        let dpDone = AtomicCounter()
        let pLo = progressRange.lowerBound
        let pSpan = progressRange.upperBound - pLo
        DispatchQueue.concurrentPerform(iterations: dpRowCount) { idx in
            if context.isCancelled() { return }
            let start = positions[idx]
            let cands = edgesByPos[idx]
            var costs = [Int](repeating: 0, count: cands.count)
            for (cIdx, cand) in cands.enumerated() {
                if context.isCancelled() { return }
                costs[cIdx] = encodeFrameBytesFast(
                    audio: audio,
                    start: start,
                    length: cand.len,
                    frameOrSampleNumber: UInt64(start),
                    isVariable: true,
                    config: config,
                    cache: cache
                )
            }
            costBox.set(idx, value: costs)
            let done = dpDone.increment()
            if (done & 15) == 0 || done == dpRowCount {
                context.report(
                    fraction: pLo + pSpan * Double(done) / Double(max(1, dpRowCount)),
                    stage: "Framing",
                    completed: done,
                    total: dpRowCount
                )
            }
        }
        try context.checkCancelled()
        let allCosts = costBox.snapshot()

        var dpCost = [Int](repeating: Int.max / 4, count: posCount)
        var dpNext = [Int](repeating: -1, count: posCount)
        dpCost[posCount - 1] = 0

        var idx = posCount - 2
        while idx >= 0 {
            let cands = edgesByPos[idx]
            let costs = allCosts[idx]
            for (cIdx, cand) in cands.enumerated() {
                let totalBytes = costs[cIdx] + dpCost[cand.endIdx]
                if totalBytes < dpCost[idx] {
                    dpCost[idx] = totalBytes
                    dpNext[idx] = cand.endIdx
                }
            }
            idx -= 1
        }

        // Reconstruct chosen frame sequence.
        var plan: [FramePlan] = []
        var cur = 0
        while cur < posCount - 1 {
            let nxt = dpNext[cur]
            guard nxt > cur else {
                return makeFixedPlan(totalSamples: total, blockSize: min(4096, blockLimit))
            }
            plan.append(FramePlan(start: positions[cur], length: positions[nxt] - positions[cur]))
            cur = nxt
        }

        // Post-DP recursive split refinement (parallel across frames).
        if config.profile == .max || config.profile == .ultra {
            let minSplitLen = max(256, minimum)
            let initialPlan = plan
            let slices = LockedPlanSlices(count: initialPlan.count)
            DispatchQueue.concurrentPerform(iterations: initialPlan.count) { fIdx in
                if context.isCancelled() { return }
                var localOut: [FramePlan] = []
                splitIfSmaller(
                    audio: audio, frame: initialPlan[fIdx], minBlockLen: minSplitLen,
                    config: config, cache: cache, out: &localOut
                )
                slices.set(fIdx, localOut)
            }
            try context.checkCancelled()
            plan = slices.flatten()
        }
        return plan
    }

    private static func splitIfSmaller(
        audio: AudioBuffer,
        frame: FramePlan,
        minBlockLen: Int,
        config: EncoderConfig,
        cache: FrameEncodingCache,
        out: inout [FramePlan]
    ) {
        let len = frame.length
        let minimum = config.minimumBlockSize
        let isLast = (frame.start + len == audio.frameCount)
        guard len >= minBlockLen * 2 else {
            out.append(frame)
            return
        }
        if isConstantRegion(audio: audio, start: frame.start, length: len) {
            out.append(frame)
            return
        }

        var splitOffsets = Set<Int>()
        let half = len / 2
        if half >= minimum && (isLast || (len - half) >= minimum) {
            splitOffsets.insert(half)
        }
        let alignedHalf = half & ~255
        if alignedHalf >= minimum && (isLast || (len - alignedHalf) >= minimum) {
            splitOffsets.insert(alignedHalf)
        }
        if len.trailingZeroBitCount < 6 {
            for align in [1024, 256] where len > align + minimum {
                let leftAligned = ((len - minimum) / align) * align
                if leftAligned >= minimum && (len - leftAligned) >= (isLast ? 16 : minimum) {
                    splitOffsets.insert(leftAligned)
                }
                let rightStub = len - leftAligned
                if rightStub >= minimum && leftAligned >= (isLast ? 16 : minimum) {
                    splitOffsets.insert(rightStub)
                }
            }
        }

        let wholeBytes = encodeFrameBytesFast(
            audio: audio, start: frame.start, length: len,
            frameOrSampleNumber: UInt64(frame.start), isVariable: true, config: config, cache: cache
        )
        var bestSplitBytes = wholeBytes
        var bestOffset = 0
        for offset in splitOffsets.sorted() {
            let leftBytes = encodeFrameBytesFast(
                audio: audio, start: frame.start, length: offset,
                frameOrSampleNumber: UInt64(frame.start), isVariable: true, config: config, cache: cache
            )
            let rightBytes = encodeFrameBytesFast(
                audio: audio, start: frame.start + offset, length: len - offset,
                frameOrSampleNumber: UInt64(frame.start + offset), isVariable: true, config: config, cache: cache
            )
            if leftBytes + rightBytes < bestSplitBytes {
                bestSplitBytes = leftBytes + rightBytes
                bestOffset = offset
            }
        }

        if bestOffset > 0 {
            splitIfSmaller(audio: audio, frame: FramePlan(start: frame.start, length: bestOffset), minBlockLen: minBlockLen, config: config, cache: cache, out: &out)
            splitIfSmaller(audio: audio, frame: FramePlan(start: frame.start + bestOffset, length: len - bestOffset), minBlockLen: minBlockLen, config: config, cache: cache, out: &out)
        } else {
            out.append(frame)
        }
    }

    private static func isConstantRegion(audio: AudioBuffer, start: Int, length: Int) -> Bool {
        guard length > 0 else { return true }
        let end = start + length
        for ch in audio.channels {
            let v = ch[start]
            var i = start + 1
            while i < end {
                if ch[i] != v { return false }
                i += 1
            }
        }
        return true
    }

    private final class LockedTrialSlices<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var slices: [[T]]
        init(count: Int) { self.slices = [[T]](repeating: [], count: count) }
        func set(_ i: Int, _ val: [T]) { lock.lock(); slices[i] = val; lock.unlock() }
        func flatten() -> [T] {
            lock.lock()
            defer { lock.unlock() }
            var out: [T] = []
            for s in slices { out.append(contentsOf: s) }
            return out
        }
    }

    /// Partition-aware split refinement on ACTUAL encoded bytes: tests splitting poorly-factored
    /// frames into a power-of-2-aligned main body + short stub (prefix or suffix) to unlock deep Rice partitioning.
    private static func alignSplitsOptimal(
        audio: AudioBuffer,
        frames: [EncodedFrameResult],
        config: EncoderConfig,
        cache: FrameEncodingCache,
        context: EncodeContext
    ) throws -> [EncodedFrameResult] {
        let minimum = config.minimumBlockSize
        let blockLimit = config.blockSizeLimit(sampleRate: audio.sampleRate)
        let total = audio.frameCount
        guard frames.count <= 8192 else { return frames }
        let strictLong = frames.count > 256

        struct SplitTrial: Sendable {
            let frameIdx: Int
            let cut: Int
        }
        let trialSlices = LockedTrialSlices<SplitTrial>(count: frames.count)
        DispatchQueue.concurrentPerform(iterations: frames.count) { i in
            if context.isCancelled() { return }
            let frame = frames[i]
            let len = frame.plan.length
            let start = frame.plan.start
            let end = start + len
            let isLast = (end == total)
            let minRight = isLast ? 16 : minimum
            guard len >= max(512, minimum + minRight),
                  !isConstantRegion(audio: audio, start: start, length: len)
            else { return }

            let poorlyAligned = len.trailingZeroBitCount < 6
            let scanInterior = (config.profile == .ultra && len >= (strictLong ? 2048 : 1024))
            guard poorlyAligned || scanInterior || len >= (strictLong ? 4096 : 8192) else { return }

            var cuts = Set<Int>()
            let aligns = (len >= 4096) ? [1024, 512, 256] : [256, 128]
            for align in aligns {
                let mainLen = min(blockLimit, ((len - minRight) / align) * align)
                if mainLen >= minimum && (len - mainLen) >= minRight && mainLen < len {
                    cuts.insert(start + mainLen)
                }
                let mainRight = min(blockLimit, ((len - minimum) / align) * align)
                if mainRight >= minRight && (len - mainRight) >= minimum && mainRight < len {
                    cuts.insert(end - mainRight)
                }
            }
            if poorlyAligned || (strictLong && len >= 4096) {
                let midAligned = (len / 2) & ~255
                if midAligned >= minimum && (len - midAligned) >= minRight {
                    cuts.insert(start + midAligned)
                }
            }
            if scanInterior {
                let step = (len >= 12288) ? 1024 : (len >= 4096 ? 512 : 256)
                var off = max(minimum, step)
                while off <= len - minRight {
                    cuts.insert(start + off)
                    off += step
                }
            }
            let fastWhole = encodeFrameBytesFast(
                audio: audio, start: start, length: len,
                frameOrSampleNumber: UInt64(start), isVariable: true, config: config, cache: cache
            )
            var scoredCuts: [(cut: Int, fastBytes: Int)] = []
            for c in cuts.sorted() {
                if context.isCancelled() { return }
                let fL = encodeFrameBytesFast(
                    audio: audio, start: start, length: c - start,
                    frameOrSampleNumber: UInt64(start), isVariable: true, config: config, cache: cache
                )
                let fR = encodeFrameBytesFast(
                    audio: audio, start: c, length: end - c,
                    frameOrSampleNumber: UInt64(c), isVariable: true, config: config, cache: cache
                )
                scoredCuts.append((c, fL + fR))
            }
            scoredCuts.sort { $0.fastBytes < $1.fastBytes }
            let capBytes = strictLong
                ? (fastWhole + max(16, fastWhole / 400))
                : (fastWhole + max(64, fastWhole / 50))
            let keepSplits = strictLong ? 1 : 2
            var localTrials: [SplitTrial] = []
            for cand in scoredCuts.prefix(keepSplits) where cand.fastBytes <= capBytes {
                localTrials.append(SplitTrial(frameIdx: i, cut: cand.cut))
            }
            if !localTrials.isEmpty { trialSlices.set(i, localTrials) }
        }
        try context.checkCancelled()
        let trials = trialSlices.flatten()
        guard !trials.isEmpty else { return frames }

        let splitTrials = trials
        let leftBox = LockedFrameResults(count: splitTrials.count)
        let rightBox = LockedFrameResults(count: splitTrials.count)
        DispatchQueue.concurrentPerform(iterations: splitTrials.count) { tIdx in
            if context.isCancelled() { return }
            let t = splitTrials[tIdx]
            let plan = frames[t.frameIdx].plan
            let leftLen = t.cut - plan.start
            let rightLen = (plan.start + plan.length) - t.cut
            let left = encodeFrameCached(
                audio: audio, start: plan.start, length: leftLen,
                frameOrSampleNumber: UInt64(plan.start), isVariable: true, config: config, cache: cache
            )
            let right = encodeFrameCached(
                audio: audio, start: t.cut, length: rightLen,
                frameOrSampleNumber: UInt64(t.cut), isVariable: true, config: config, cache: cache
            )
            leftBox.set(tIdx, value: left)
            rightBox.set(tIdx, value: right)
        }
        try context.checkCancelled()
        let lefts = leftBox.snapshot()
        let rights = rightBox.snapshot()

        var bestSplit = [Int: (EncodedFrameResult, EncodedFrameResult, Int)]()
        for tIdx in 0..<trials.count {
            let fIdx = trials[tIdx].frameIdx
            let candBytes = lefts[tIdx].bytes.count + rights[tIdx].bytes.count
            let origBytes = frames[fIdx].bytes.count
            if candBytes < origBytes && candBytes < (bestSplit[fIdx]?.2 ?? Int.max) {
                bestSplit[fIdx] = (lefts[tIdx], rights[tIdx], candBytes)
            }
        }
        guard !bestSplit.isEmpty else { return frames }

        var out: [EncodedFrameResult] = []
        out.reserveCapacity(frames.count + bestSplit.count)
        for (i, f) in frames.enumerated() {
            if let s = bestSplit[i] {
                out.append(s.0)
                out.append(s.1)
            } else {
                out.append(f)
            }
        }
        return out
    }

    /// Coupled phase-slide refinement on ACTUAL encoded bytes: slides BOTH endpoints of interior
    /// frame `i` together by `d`, preserving frame `i`'s exact power-of-2 divisibility (`tz`) so
    /// its Rice partition comb locks onto musical beat/transient phase without losing partition depth.
    private static func slideBoundariesOptimal(
        audio: AudioBuffer,
        frames: [EncodedFrameResult],
        config: EncoderConfig,
        cache: FrameEncodingCache,
        context: EncodeContext
    ) throws -> [EncodedFrameResult] {
        let n = frames.count
        guard config.profile == .ultra, n >= 3, n <= 8192 else { return frames }
        let minimum = config.minimumBlockSize
        let blockLimit = config.blockSizeLimit(sampleRate: audio.sampleRate)
        let total = audio.frameCount

        struct SlideTrial: Sendable {
            let centerIdx: Int // slides frame[centerIdx], modifying centerIdx-1, centerIdx, centerIdx+1
            let delta: Int
        }
        let trialSlices = LockedTrialSlices<SlideTrial>(count: n)
        let offsets = (n > 256)
            ? [-64, -32, -16, 16, 32, 64]
            : [-96, -64, -48, -32, -16, -8, 8, 16, 32, 48, 64, 96]

        DispatchQueue.concurrentPerform(iterations: n - 2) { idx in
            if context.isCancelled() { return }
            let i = idx + 1
            let pStart = frames[i - 1].plan.start
            let a = frames[i].plan.start
            let b = a + frames[i].plan.length
            let nextEnd = frames[i + 1].plan.start + frames[i + 1].plan.length
            let isLastRight = (nextEnd == total)
            let minRight = isLastRight ? 16 : minimum

            let fastOrig = encodeFrameBytesFast(
                audio: audio, start: pStart, length: a - pStart,
                frameOrSampleNumber: UInt64(pStart), isVariable: true, config: config, cache: cache
            ) + encodeFrameBytesFast(
                audio: audio, start: a, length: b - a,
                frameOrSampleNumber: UInt64(a), isVariable: true, config: config, cache: cache
            ) + encodeFrameBytesFast(
                audio: audio, start: b, length: nextEnd - b,
                frameOrSampleNumber: UInt64(b), isVariable: true, config: config, cache: cache
            )

            var bestD = 0
            var bestFast = Int.max
            for d in offsets {
                let na = a + d
                let nb = b + d
                let lPrev = na - pStart
                let lNext = nextEnd - nb
                guard lPrev >= minimum && lPrev <= blockLimit && lNext >= minRight && lNext <= blockLimit else { continue }
                let f = encodeFrameBytesFast(
                    audio: audio, start: pStart, length: lPrev,
                    frameOrSampleNumber: UInt64(pStart), isVariable: true, config: config, cache: cache
                ) + encodeFrameBytesFast(
                    audio: audio, start: na, length: b - a,
                    frameOrSampleNumber: UInt64(na), isVariable: true, config: config, cache: cache
                ) + encodeFrameBytesFast(
                    audio: audio, start: nb, length: lNext,
                    frameOrSampleNumber: UInt64(nb), isVariable: true, config: config, cache: cache
                )
                if f < bestFast {
                    bestFast = f
                    bestD = d
                }
            }
            let maxAllowed = (n > 256) ? (fastOrig + max(12, fastOrig / 600)) : (fastOrig + max(32, fastOrig / 100))
            if bestD != 0 && bestFast <= maxAllowed {
                trialSlices.set(i, [SlideTrial(centerIdx: i, delta: bestD)])
            }
        }
        try context.checkCancelled()
        let trials = trialSlices.flatten()
        guard !trials.isEmpty else { return frames }

        let slideTrials = trials
        let prevBox = LockedFrameResults(count: slideTrials.count)
        let midBox = LockedFrameResults(count: slideTrials.count)
        let nextBox = LockedFrameResults(count: slideTrials.count)
        DispatchQueue.concurrentPerform(iterations: slideTrials.count) { tIdx in
            if context.isCancelled() { return }
            let t = slideTrials[tIdx]
            let i = t.centerIdx
            let pStart = frames[i - 1].plan.start
            let na = frames[i].plan.start + t.delta
            let midLen = frames[i].plan.length
            let nb = na + midLen
            let nextEnd = frames[i + 1].plan.start + frames[i + 1].plan.length
            prevBox.set(tIdx, value: encodeFrameCached(
                audio: audio, start: pStart, length: na - pStart,
                frameOrSampleNumber: UInt64(pStart), isVariable: true, config: config, cache: cache
            ))
            midBox.set(tIdx, value: encodeFrameCached(
                audio: audio, start: na, length: midLen,
                frameOrSampleNumber: UInt64(na), isVariable: true, config: config, cache: cache
            ))
            nextBox.set(tIdx, value: encodeFrameCached(
                audio: audio, start: nb, length: nextEnd - nb,
                frameOrSampleNumber: UInt64(nb), isVariable: true, config: config, cache: cache
            ))
        }
        try context.checkCancelled()
        let prevs = prevBox.snapshot()
        let mids = midBox.snapshot()
        let nexts = nextBox.snapshot()

        // Independent-set DP over disjoint triples `(i-1, i, i+1)` (selecting i consumes i-1, i, i+1).
        var bestMove = [Int: (p: EncodedFrameResult, m: EncodedFrameResult, r: EncodedFrameResult, saving: Int)]()
        for tIdx in 0..<trials.count {
            let i = trials[tIdx].centerIdx
            let orig = frames[i - 1].bytes.count + frames[i].bytes.count + frames[i + 1].bytes.count
            let cand = prevs[tIdx].bytes.count + mids[tIdx].bytes.count + nexts[tIdx].bytes.count
            let saving = orig - cand
            if saving > 0 && saving > (bestMove[i]?.saving ?? 0) {
                bestMove[i] = (prevs[tIdx], mids[tIdx], nexts[tIdx], saving)
            }
        }
        guard !bestMove.isEmpty else { return frames }

        // DP over center indices 1...(n-2); selecting center i locks frames i-1..i+1 so next valid center is i+3.
        var dp = [Int](repeating: 0, count: n + 3)
        var take = [Bool](repeating: false, count: n)
        for i in stride(from: n - 2, through: 1, by: -1) {
            dp[i] = dp[i + 1]
            if let mv = bestMove[i], mv.saving + dp[i + 3] > dp[i] {
                dp[i] = mv.saving + dp[i + 3]
                take[i] = true
            }
        }
        guard dp[1] > 0 else { return frames }

        var updated = frames
        var i = 1
        while i <= n - 2 {
            if take[i], let mv = bestMove[i] {
                updated[i - 1] = mv.p
                updated[i] = mv.m
                updated[i + 1] = mv.r
                i += 3
            } else {
                i += 1
            }
        }
        return updated
    }

    /// Optimal non-overlapping DP boundary nudging on ACTUAL encoded bytes: shifts interior cuts
    /// to align block lengths to powers of two or tighten onset/wasted-bit transitions.
    private static func nudgeBoundariesOptimal(
        audio: AudioBuffer,
        frames: [EncodedFrameResult],
        config: EncoderConfig,
        cache: FrameEncodingCache,
        context: EncodeContext,
        maxPassesOverride: Int? = nil
    ) throws -> [EncodedFrameResult] {
        let minimum = config.minimumBlockSize
        let blockLimit = config.blockSizeLimit(sampleRate: audio.sampleRate)
        let total = audio.frameCount
        var current = frames
        let passes = maxPassesOverride ?? ((current.count <= 4096 && config.profile == .ultra) ? 2 : 1)

        for _ in 0..<passes {
            try context.checkCancelled()
            let n = current.count
            guard n >= 2, n <= 16384 else { break }
            let dense = (n > 96)

            struct NudgeTrial: Sendable {
                let boundaryIdx: Int // boundary between frame[i] and frame[i+1]
                let newCut: Int
            }
            let inputSnapshot = current
            let trialSlices = LockedTrialSlices<NudgeTrial>(count: n - 1)

            // Parallelize fast candidate screening across all interior boundaries.
            DispatchQueue.concurrentPerform(iterations: n - 1) { i in
                if context.isCancelled() { return }
                let a = inputSnapshot[i].plan.start
                let b = a + inputSnapshot[i].plan.length
                let c = b + inputSnapshot[i + 1].plan.length
                let isLastRight = (c == total)
                let minRight = isLastRight ? 16 : minimum
                let lo = max(a + minimum, c - blockLimit)
                let hi = min(c - minRight, a + blockLimit)
                guard lo <= hi else { return }

                var cands = Set<Int>()
                let l1 = b - a
                let l2 = c - b

                if dense {
                    // On larger frame counts (10s clips & full-length songs), test targeted onset/transient
                    // shifts plus power-of-2 alignment cuts while promoting only strict fast-screen wins!
                    if min(l1, l2) <= 128 {
                        for d in [-3, -2, -1, 1, 2, 3] {
                            let nb = b + d
                            if nb >= lo && nb <= hi { cands.insert(nb) }
                        }
                    }
                    let shifts: [Int] = (min(l1, l2) >= 1024)
                        ? [-256, -128, -64, -32, -16, 16, 32, 64, 128, 256]
                        : [-64, -32, -16, -8, 8, 16, 32, 64]
                    for d in shifts {
                        let nb = b + d
                        if nb >= lo && nb <= hi { cands.insert(nb) }
                    }
                    if l1.trailingZeroBitCount < 6 || l2.trailingZeroBitCount < 6 {
                        let maxShift = min(512, min(l1, l2) / 2)
                        for align in [512, 256, 128, 64] {
                            let leftDown = a + (l1 / align) * align
                            let leftUp = leftDown + align
                            for nb in [leftDown, leftUp] where nb != b && abs(nb - b) <= maxShift && nb >= lo && nb <= hi {
                                cands.insert(nb)
                            }
                            let rightDown = c - (l2 / align) * align
                            let rightUp = rightDown - align
                            for nb in [rightDown, rightUp] where nb != b && abs(nb - b) <= maxShift && nb >= lo && nb <= hi {
                                cands.insert(nb)
                            }
                        }
                    }
                } else {
                    for d in [-8, -4, -2, -1, 1, 2, 4, 8] {
                        let nb = b + d
                        if nb >= lo && nb <= hi { cands.insert(nb) }
                    }
                    if min(l1, l2) >= 2048 {
                        for d in [-512, -256, 256, 512] {
                            let nb = b + d
                            if nb >= lo && nb <= hi { cands.insert(nb) }
                        }
                    }
                    let maxShift = min(512, min(l1, l2) / 2)
                    for align in [1024, 512, 256, 128, 64] {
                        let leftDown = a + (l1 / align) * align
                        let leftUp = leftDown + align
                        for nb in [leftDown, leftUp] where nb != b && abs(nb - b) <= maxShift && nb >= lo && nb <= hi {
                            cands.insert(nb)
                        }
                        let rightDown = c - (l2 / align) * align
                        let rightUp = rightDown - align
                        for nb in [rightDown, rightUp] where nb != b && abs(nb - b) <= maxShift && nb >= lo && nb <= hi {
                            cands.insert(nb)
                        }
                    }
                }
                guard !cands.isEmpty else { return }

                let fastOrig = encodeFrameBytesFast(
                    audio: audio, start: a, length: l1,
                    frameOrSampleNumber: UInt64(a), isVariable: true, config: config, cache: cache
                ) + encodeFrameBytesFast(
                    audio: audio, start: b, length: l2,
                    frameOrSampleNumber: UInt64(b), isVariable: true, config: config, cache: cache
                )
                var scored: [(nb: Int, fastBytes: Int)] = []
                scored.reserveCapacity(cands.count)
                for nb in cands.sorted() {
                    if context.isCancelled() { return }
                    let fL = encodeFrameBytesFast(
                        audio: audio, start: a, length: nb - a,
                        frameOrSampleNumber: UInt64(a), isVariable: true, config: config, cache: cache
                    )
                    let fR = encodeFrameBytesFast(
                        audio: audio, start: nb, length: c - nb,
                        frameOrSampleNumber: UInt64(nb), isVariable: true, config: config, cache: cache
                    )
                    scored.append((nb, fL + fR))
                }
                scored.sort { $0.fastBytes < $1.fastBytes }
                let keepLimit = dense ? (n <= 512 ? 2 : 1) : (n <= 32 ? 3 : 2)
                let maxAllowed = dense
                    ? (fastOrig + max(16, fastOrig / 400))
                    : (fastOrig + max(48, fastOrig / 20))
                var localTrials: [NudgeTrial] = []
                for item in scored.prefix(keepLimit) where item.fastBytes <= maxAllowed {
                    localTrials.append(NudgeTrial(boundaryIdx: i, newCut: item.nb))
                }
                if !localTrials.isEmpty { trialSlices.set(i, localTrials) }
            }
            try context.checkCancelled()
            let trials = trialSlices.flatten()
            guard !trials.isEmpty else { break }

            let nudgeTrials = trials
            let inputFrames = current
            let leftBox = LockedFrameResults(count: nudgeTrials.count)
            let rightBox = LockedFrameResults(count: nudgeTrials.count)
            DispatchQueue.concurrentPerform(iterations: nudgeTrials.count) { tIdx in
                if context.isCancelled() { return }
                let t = nudgeTrials[tIdx]
                let a = inputFrames[t.boundaryIdx].plan.start
                let c = inputFrames[t.boundaryIdx + 1].plan.start + inputFrames[t.boundaryIdx + 1].plan.length
                let left = encodeFrameCached(
                    audio: audio, start: a, length: t.newCut - a,
                    frameOrSampleNumber: UInt64(a), isVariable: true, config: config, cache: cache
                )
                let right = encodeFrameCached(
                    audio: audio, start: t.newCut, length: c - t.newCut,
                    frameOrSampleNumber: UInt64(t.newCut), isVariable: true, config: config, cache: cache
                )
                leftBox.set(tIdx, value: left)
                rightBox.set(tIdx, value: right)
            }
            try context.checkCancelled()
            let lefts = leftBox.snapshot()
            let rights = rightBox.snapshot()

            // Pick best saving per boundary, then solve exact independent-set DP so no frame has
            // both ends shifted simultaneously in the same pass.
            var bestMove = [Int: (left: EncodedFrameResult, right: EncodedFrameResult, saving: Int)]()
            for tIdx in 0..<trials.count {
                let i = trials[tIdx].boundaryIdx
                let orig = current[i].bytes.count + current[i + 1].bytes.count
                let cand = lefts[tIdx].bytes.count + rights[tIdx].bytes.count
                let saving = orig - cand
                if saving > 0 && saving > (bestMove[i]?.saving ?? 0) {
                    bestMove[i] = (lefts[tIdx], rights[tIdx], saving)
                }
            }
            guard !bestMove.isEmpty else { break }

            // DP over boundaries 0..<(n-1): picking boundary i consumes frames i and i+1, skipping i+1.
            let m = n - 1
            var dp = [Int](repeating: 0, count: m + 2)
            var take = [Bool](repeating: false, count: m)
            for i in (0..<m).reversed() {
                dp[i] = dp[i + 1]
                if let mv = bestMove[i], mv.saving + dp[i + 2] > dp[i] {
                    dp[i] = mv.saving + dp[i + 2]
                    take[i] = true
                }
            }
            guard dp[0] > 0 else { break }

            var updated = current
            var i = 0
            while i < m {
                if take[i], let mv = bestMove[i] {
                    updated[i] = mv.left
                    updated[i + 1] = mv.right
                    i += 2
                } else {
                    i += 1
                }
            }
            current = updated
        }
        return current
    }

    /// Choose the least expensive disjoint set of adjacent merges per pass.
    /// All comparisons include real headers, byte padding and checksums.
    private static func mergeAdjacentOptimal(
        audio: AudioBuffer,
        frames: [EncodedFrameResult],
        config: EncoderConfig,
        cache: FrameEncodingCache,
        context: EncodeContext
    ) throws -> [EncodedFrameResult] {
        let blockLimit = config.blockSizeLimit(sampleRate: audio.sampleRate)
        var current = frames
        var changedStarts: Set<Int>?
        let maxPasses = (audio.frameCount > 500_000) ? 2 : 3
        for _ in 0..<maxPasses {
            try context.checkCancelled()
            let input = current
            let n = input.count
            guard n >= 2, n <= 8192 else { break }
            let changedFilter = changedStarts
            let eligibleFlags = LockedBoolArray(count: n - 1)
            DispatchQueue.concurrentPerform(iterations: n - 1) { i in
                if context.isCancelled() { return }
                let a = input[i].plan
                let b = input[i + 1].plan
                if let changedFilter, !changedFilter.contains(a.start), !changedFilter.contains(b.start) {
                    return
                }
                let length = a.length + b.length
                guard length <= blockLimit else { return }
                if n > 48 {
                    let fMerged = encodeFrameBytesFast(
                        audio: audio, start: a.start, length: length,
                        frameOrSampleNumber: UInt64(a.start), isVariable: true, config: config, cache: cache
                    )
                    let fPair = encodeFrameBytesFast(
                        audio: audio, start: a.start, length: a.length,
                        frameOrSampleNumber: UInt64(a.start), isVariable: true, config: config, cache: cache
                    ) + encodeFrameBytesFast(
                        audio: audio, start: b.start, length: b.length,
                        frameOrSampleNumber: UInt64(b.start), isVariable: true, config: config, cache: cache
                    )
                    let slack = (audio.frameCount > 500_000) ? max(8, fPair / 100) : max(16, fPair / 25)
                    if fMerged <= fPair + slack {
                        eligibleFlags.set(i, true)
                    }
                } else {
                    eligibleFlags.set(i, true)
                }
            }
            try context.checkCancelled()
            let flags = eligibleFlags.snapshot()
            let indices = (0..<(n - 1)).filter { flags[$0] }
            if indices.isEmpty { break }
            let box = LockedFrameResults(count: indices.count)
            DispatchQueue.concurrentPerform(iterations: indices.count) { j in
                if context.isCancelled() { return }
                let i = indices[j]
                let plan = input[i].plan
                let candidate = encodeFrameCached(
                    audio: audio,
                    start: plan.start,
                    length: plan.length + input[i + 1].plan.length,
                    frameOrSampleNumber: UInt64(plan.start),
                    isVariable: true,
                    config: config,
                    cache: cache
                )
                box.set(j, value: candidate)
            }
            try context.checkCancelled()

            let pairs = Dictionary(uniqueKeysWithValues: zip(indices, box.snapshot()))
            var cost = [Int](repeating: 0, count: n + 1)
            var join = [Bool](repeating: false, count: n)
            for i in (0..<n).reversed() {
                cost[i] = input[i].bytes.count + cost[i + 1]
                if let pair = pairs[i], pair.bytes.count + cost[i + 2] <= cost[i] {
                    cost[i] = pair.bytes.count + cost[i + 2]
                    join[i] = true
                }
            }
            var merged: [EncodedFrameResult] = []
            var starts = Set<Int>()
            var i = 0
            while i < n {
                if join[i], let pair = pairs[i] {
                    merged.append(pair)
                    starts.insert(pair.plan.start)
                    i += 2
                } else {
                    merged.append(input[i])
                    i += 1
                }
            }
            if starts.isEmpty { break }
            current = merged
            changedStarts = starts
        }
        return current
    }

    private static func encodeFramesList(
        audio: AudioBuffer,
        plan: [FramePlan],
        isVariable: Bool,
        config: EncoderConfig,
        cache: FrameEncodingCache,
        context: EncodeContext,
        progressRange: ClosedRange<Double>? = nil
    ) throws -> [EncodedFrameResult] {
        let frameCount = plan.count
        guard frameCount > 0 else { return [] }
        let resultsBox = LockedFrameResults(count: frameCount)
        let doneCounter = AtomicCounter()
        let stage = config.refineFinalModels ? "Refining" : "Encoding"
        if frameCount > 1 {
            DispatchQueue.concurrentPerform(iterations: frameCount) { idx in
                if context.isCancelled() { return }
                let f = plan[idx]
                let num = isVariable ? UInt64(f.start) : UInt64(idx)
                let res = encodeFrameCached(
                    audio: audio,
                    start: f.start,
                    length: f.length,
                    frameOrSampleNumber: num,
                    isVariable: isVariable,
                    config: config,
                    cache: cache
                )
                resultsBox.set(idx, value: res)
                if let range = progressRange {
                    let done = doneCounter.increment()
                    let frac = range.lowerBound + (range.upperBound - range.lowerBound) * Double(done) / Double(frameCount)
                    context.report(fraction: frac, stage: stage, completed: done, total: frameCount)
                }
            }
            try context.checkCancelled()
        } else {
            try context.checkCancelled()
            let f = plan[0]
            let res = encodeFrameCached(
                audio: audio,
                start: f.start,
                length: f.length,
                frameOrSampleNumber: 0,
                isVariable: isVariable,
                config: config,
                cache: cache
            )
            resultsBox.set(0, value: res)
            if let range = progressRange {
                context.report(fraction: range.upperBound, stage: stage, completed: 1, total: 1)
            }
        }
        return resultsBox.snapshot()
    }

    private static func encodePlan(
        audio: AudioBuffer,
        plan: [FramePlan],
        isVariable: Bool,
        fixedBlockSize: Int?,
        config: EncoderConfig,
        md5: [UInt8],
        refineBoundaries: Bool,
        runPhaseSlide: Bool = false,
        cache: FrameEncodingCache,
        context: EncodeContext,
        progressRange: ClosedRange<Double> = 0.3...0.9
    ) throws -> EncodedPlan {
        let encodeEnd = (isVariable && refineBoundaries)
            ? (progressRange.lowerBound + (progressRange.upperBound - progressRange.lowerBound) * 0.86)
            : progressRange.upperBound
        var encodedFrames = try encodeFramesList(
            audio: audio,
            plan: plan,
            isVariable: isVariable,
            config: config,
            cache: cache,
            context: context,
            progressRange: progressRange.lowerBound...encodeEnd
        )

        if isVariable && refineBoundaries {
            context.report(fraction: encodeEnd, stage: "Refining", force: true)
            encodedFrames = try alignSplitsOptimal(
                audio: audio, frames: encodedFrames, config: config, cache: cache, context: context
            )
            if runPhaseSlide {
                encodedFrames = try slideBoundariesOptimal(
                    audio: audio, frames: encodedFrames, config: config, cache: cache, context: context
                )
            }
            encodedFrames = try nudgeBoundariesOptimal(
                audio: audio, frames: encodedFrames, config: config, cache: cache, context: context
            )
            if encodedFrames.count >= 2 && encodedFrames.count <= 8192 {
                let beforeMergeCount = encodedFrames.count
                encodedFrames = try mergeAdjacentOptimal(
                    audio: audio, frames: encodedFrames, config: config, cache: cache, context: context
                )
                // Re-nudge boundaries affected by merges so merged frames lock to exact transitions.
                if encodedFrames.count != beforeMergeCount && config.profile == .ultra {
                    encodedFrames = try nudgeBoundariesOptimal(
                        audio: audio, frames: encodedFrames, config: config, cache: cache,
                        context: context, maxPassesOverride: 1
                    )
                }
            }
            context.report(fraction: progressRange.upperBound, stage: "Refining")
        }

        return finalizeStream(
            audio: audio,
            encodedFrames: encodedFrames,
            isVariable: isVariable,
            fixedBlockSize: fixedBlockSize,
            config: config,
            md5: md5
        )
    }

    private static func finalizeStream(
        audio: AudioBuffer,
        encodedFrames initialFrames: [EncodedFrameResult],
        isVariable: Bool,
        fixedBlockSize: Int?,
        config: EncoderConfig,
        md5: [UInt8]
    ) -> EncodedPlan {
        var encodedFrames = initialFrames

        // If merges produced a uniform plan, reuse the encoded subframes.
        // Only the sample number, blocking strategy and CRCs need to change.
        var fixedSize = fixedBlockSize
        if isVariable && isFixedCompatible(plan: encodedFrames.map(\.plan)) {
            fixedSize = encodedFrames[0].plan.length
            for (index, frame) in encodedFrames.enumerated() {
                let oldHeader = frameHeaderSize(blockSize: frame.plan.length, sampleRate: audio.sampleRate,
                    frameOrSampleNumber: UInt64(frame.plan.start), subset: config.subset)
                var writer = BitWriter(capacity: frame.bytes.count)
                writeFrameHeader(blockSize: frame.plan.length, sampleRate: audio.sampleRate,
                    channels: audio.channelCount, bps: audio.bitsPerSample, assignment: frame.assignment,
                    isVariable: false, frameOrSampleNumber: UInt64(index), subset: config.subset, to: &writer)
                writer.writeBytes(Array(frame.bytes[oldHeader..<(frame.bytes.count - 2)]))
                let crc = FLACCRC.crc16(writer.bytes)
                writer.writeByte(UInt8(crc >> 8))
                writer.writeByte(UInt8(truncatingIfNeeded: crc))
                encodedFrames[index] = EncodedFrameResult(plan: frame.plan, bytes: writer.bytes,
                    assignment: frame.assignment, subframeTypes: frame.subframeTypes)
            }
        }

        var minFrameSize = Int.max
        var maxFrameSize = 0
        var minBlockSize = Int.max
        var maxBlockSize = 0
        var assignCounts: [String: Int] = [:]
        var subframeCounts: [String: Int] = [:]

        var totalFrameBytes = 0
        for f in encodedFrames {
            let sz = f.bytes.count
            totalFrameBytes += sz
            if sz < minFrameSize { minFrameSize = sz }
            if sz > maxFrameSize { maxFrameSize = sz }
            let bs = f.plan.length
            // RFC 9639 §8.2 excludes the last frame from the minimum.
            if f.plan.start + bs < audio.frameCount { minBlockSize = min(minBlockSize, bs) }
            if bs > maxBlockSize { maxBlockSize = bs }
            assignCounts[f.assignment.label, default: 0] += 1
            for t in f.subframeTypes {
                subframeCounts[t, default: 0] += 1
            }
        }

        if let fixedBS = fixedSize {
            minBlockSize = fixedBS
            maxBlockSize = fixedBS
        } else {
            minBlockSize = min(minBlockSize, maxBlockSize)
            maxBlockSize = max(minBlockSize, maxBlockSize)
        }

        var out = [UInt8]()
        out.reserveCapacity(42 + totalFrameBytes)
        appendStreamHeader(
            to: &out,
            minBlockSize: minBlockSize,
            maxBlockSize: maxBlockSize,
            minFrameSize: min(minFrameSize == Int.max ? 0 : minFrameSize, 0xFFFFFF),
            maxFrameSize: min(maxFrameSize, 0xFFFFFF),
            sampleRate: audio.sampleRate,
            channels: audio.channelCount,
            bps: audio.bitsPerSample,
            totalSamples: UInt64(audio.frameCount),
            md5: md5
        )
        for f in encodedFrames {
            out.append(contentsOf: f.bytes)
        }

        let inputBytes = audio.frameCount * audio.channelCount * ((audio.bitsPerSample + 7) / 8)
        let stats = EncodeStats(
            inputBytes: inputBytes,
            outputBytes: out.count,
            frameCount: encodedFrames.count,
            minBlockSize: minBlockSize,
            maxBlockSize: maxBlockSize,
            usedVariableBlockSize: fixedSize == nil,
            channelAssignmentCounts: assignCounts,
            subframeTypeCounts: subframeCounts
        )
        return (Data(out), stats, encodedFrames.map(\.plan))
    }

    private static func encodeFrameBytesFast(
        audio: AudioBuffer,
        start: Int,
        length: Int,
        frameOrSampleNumber: UInt64,
        isVariable: Bool,
        config: EncoderConfig,
        cache: FrameEncodingCache?
    ) -> Int {
        let key = FramePlan(start: start, length: length)
        let headerBytes = frameHeaderSize(
            blockSize: length,
            sampleRate: audio.sampleRate,
            frameOrSampleNumber: frameOrSampleNumber,
            subset: config.subset
        )
        if let cached = cache?.getFastPayloadBytes(key) {
            return headerBytes + cached + 2
        }

        let bps = audio.bitsPerSample
        let chCount = audio.channelCount
        let end = start + length

        var left = [Int64](repeating: 0, count: length)
        for i in 0..<length { left[i] = Int64(audio.channels[0][start + i]) }

        let subLBits = left.withUnsafeBufferPointer {
            SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps, config: config, sampleRate: audio.sampleRate)
        }

        let payloadBits: Int
        if chCount == 2 {
            var right = [Int64](repeating: 0, count: length)
            var mid = [Int64](repeating: 0, count: length)
            var side = [Int64](repeating: 0, count: length)
            for i in 0..<length {
                let l = left[i]
                let r = Int64(audio.channels[1][start + i])
                right[i] = r
                mid[i] = (l &+ r) >> 1
                side[i] = l &- r
            }
            // Identical stereo channels have L = R = mid and zero side.
            // Reuse the exact same subframe cost for all three roles.
            let mono = left == right
            let subRBits = mono ? subLBits : right.withUnsafeBufferPointer {
                SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps, config: config, sampleRate: audio.sampleRate)
            }
            let subMBits = mono ? subLBits : mid.withUnsafeBufferPointer {
                SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps, config: config, sampleRate: audio.sampleRate)
            }
            let subSBits = side.withUnsafeBufferPointer {
                SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps + 1, config: config, sampleRate: audio.sampleRate)
            }
            payloadBits = min(
                subLBits + subRBits,
                min(subLBits + subSBits, min(subSBits + subRBits, subMBits + subSBits))
            )
        } else {
            var sum = subLBits
            if chCount > 1 {
                var buf = [Int64](repeating: 0, count: length)
                for ch in 1..<chCount {
                    for i in start..<end { buf[i - start] = Int64(audio.channels[ch][i]) }
                    sum += buf.withUnsafeBufferPointer {
                        SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps, config: config, sampleRate: audio.sampleRate)
                    }
                }
            }
            payloadBits = sum
        }

        let alignedPayloadBytes = (payloadBits + 7) / 8
        cache?.setFastPayloadBytes(key, value: alignedPayloadBytes)
        return headerBytes + alignedPayloadBytes + 2
    }

    private static func wrapCachedFrame(
        payload: CachedSubframePayload,
        plan: FramePlan,
        audio: AudioBuffer,
        isVariable: Bool,
        frameOrSampleNumber: UInt64,
        subset: Bool
    ) -> EncodedFrameResult {
        var writer = BitWriter(capacity: payload.payloadBytes.count + 20)
        writeFrameHeader(
            blockSize: plan.length,
            sampleRate: audio.sampleRate,
            channels: audio.channelCount,
            bps: audio.bitsPerSample,
            assignment: payload.assignment,
            isVariable: isVariable,
            frameOrSampleNumber: frameOrSampleNumber,
            subset: subset,
            to: &writer
        )
        writer.writeBytes(payload.payloadBytes)
        var frameBytes = writer.bytes
        let crc16 = FLACCRC.crc16(frameBytes)
        frameBytes.append(UInt8(truncatingIfNeeded: crc16 >> 8))
        frameBytes.append(UInt8(truncatingIfNeeded: crc16))
        return EncodedFrameResult(
            plan: plan,
            bytes: frameBytes,
            assignment: payload.assignment,
            subframeTypes: payload.subframeTypes
        )
    }

    private final class LockedSubframes: @unchecked Sendable {
        private let lock = NSLock()
        private var subs: [EncodedSubframe?]
        init(count: Int) { self.subs = [EncodedSubframe?](repeating: nil, count: count) }
        func set(_ i: Int, _ val: EncodedSubframe) {
            lock.lock(); subs[i] = val; lock.unlock()
        }
        func get(_ i: Int) -> EncodedSubframe {
            lock.lock(); defer { lock.unlock() }; return subs[i]!
        }
    }

    private static func encodeFrameCached(
        audio: AudioBuffer,
        start: Int,
        length: Int,
        frameOrSampleNumber: UInt64,
        isVariable: Bool,
        config: EncoderConfig,
        cache: FrameEncodingCache
    ) -> EncodedFrameResult {
        let key = FramePlan(start: start, length: length)
        let previous = cache.getOptimal(key)
        if let cached = previous, !config.refineFinalModels || length < 128 ||
            cached.subframeTypes.allSatisfy({ $0 == "constant" }) {
            return wrapCachedFrame(
                payload: cached,
                plan: key,
                audio: audio,
                isVariable: isVariable,
                frameOrSampleNumber: frameOrSampleNumber,
                subset: config.subset
            )
        }

        let bps = audio.bitsPerSample
        let chCount = audio.channelCount

        let assignment: ChannelAssignment
        let chosenSubframes: [EncodedSubframe]

        if chCount == 2 {
            var left = [Int64](repeating: 0, count: length)
            var right = [Int64](repeating: 0, count: length)
            var mid = [Int64](repeating: 0, count: length)
            var side = [Int64](repeating: 0, count: length)
            for i in 0..<length {
                let l = Int64(audio.channels[0][start + i])
                let r = Int64(audio.channels[1][start + i])
                left[i] = l
                right[i] = r
                mid[i] = (l &+ r) >> 1
                side[i] = l &- r
            }

            let subL: EncodedSubframe?
            let subR: EncodedSubframe?
            let subM: EncodedSubframe?
            let subS: EncodedSubframe?
            if left == right {
                let encL = encodeSub(left, bps: bps, config: config, sampleRate: audio.sampleRate, fast: false)
                subL = encL
                subR = encL
                subM = encL
                subS = encodeSub(side, bps: bps + 1, config: config, sampleRate: audio.sampleRate, fast: false)
            } else if config.longStreamMode && length >= 1024 && (config.profile == .max || config.profile == .ultra) {
                // Fast stereo assignment pre-screen (~1% cost of encodeOptimal): skip full optimization
                // on stereo channels whose best possible pairing trails the fast leader by > 3%.
                let fL = left.withUnsafeBufferPointer {
                    SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps, config: config, sampleRate: audio.sampleRate)
                }
                let fR = right.withUnsafeBufferPointer {
                    SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps, config: config, sampleRate: audio.sampleRate)
                }
                let fM = mid.withUnsafeBufferPointer {
                    SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps, config: config, sampleRate: audio.sampleRate)
                }
                let fS = side.withUnsafeBufferPointer {
                    SubframeEncoder.estimateFastBits(samples: $0, count: length, bps: bps + 1, config: config, sampleRate: audio.sampleRate)
                }
                let fInd = fL + fR
                let fLS = fL + fS
                let fRS = fS + fR
                let fMS = fM + fS
                let fBest = min(min(fInd, fLS), min(fRS, fMS))
                let margin = max(320, (fBest * 4) / 100)

                let needInd = (fInd <= fBest + margin)
                let needLS = (fLS <= fBest + margin)
                let needRS = (fRS <= fBest + margin)
                let needMS = (fMS <= fBest + margin)
                let needL = needInd || needLS
                let needR = needInd || needRS
                let needM = needMS
                let needS = needLS || needRS || needMS

                var jobs: [(slot: Int, buf: [Int64], bits: Int)] = []
                if needL { jobs.append((0, left, bps)) }
                if needR { jobs.append((1, right, bps)) }
                if needM { jobs.append((2, mid, bps)) }
                if needS { jobs.append((3, side, bps + 1)) }

                let jobList = jobs
                if length >= 8192 && jobList.count > 1 {
                    let box = LockedSubframes(count: jobList.count)
                    DispatchQueue.concurrentPerform(iterations: jobList.count) { idx in
                        let job = jobList[idx]
                        box.set(idx, encodeSub(job.buf, bps: job.bits, config: config, sampleRate: audio.sampleRate, fast: false))
                    }
                    var encBySlot: [EncodedSubframe?] = [nil, nil, nil, nil]
                    for idx in 0..<jobList.count { encBySlot[jobList[idx].slot] = box.get(idx) }
                    subL = encBySlot[0]; subR = encBySlot[1]; subM = encBySlot[2]; subS = encBySlot[3]
                } else {
                    var encBySlot: [EncodedSubframe?] = [nil, nil, nil, nil]
                    for job in jobList {
                        encBySlot[job.slot] = encodeSub(job.buf, bps: job.bits, config: config, sampleRate: audio.sampleRate, fast: false)
                    }
                    subL = encBySlot[0]; subR = encBySlot[1]; subM = encBySlot[2]; subS = encBySlot[3]
                }
            } else if length >= 8192 {
                let inputs = [(left, bps), (right, bps), (mid, bps), (side, bps + 1)]
                let box = LockedSubframes(count: 4)
                DispatchQueue.concurrentPerform(iterations: 4) { idx in
                    let (buf, b) = inputs[idx]
                    box.set(idx, encodeSub(buf, bps: b, config: config, sampleRate: audio.sampleRate, fast: false))
                }
                subL = box.get(0)
                subR = box.get(1)
                subM = box.get(2)
                subS = box.get(3)
            } else {
                subL = encodeSub(left, bps: bps, config: config, sampleRate: audio.sampleRate, fast: false)
                subR = encodeSub(right, bps: bps, config: config, sampleRate: audio.sampleRate, fast: false)
                subM = encodeSub(mid, bps: bps, config: config, sampleRate: audio.sampleRate, fast: false)
                subS = encodeSub(side, bps: bps + 1, config: config, sampleRate: audio.sampleRate, fast: false)
            }

            var bestBits = Int.max
            var bestAssign: ChannelAssignment = .independent
            var bestSubs: [EncodedSubframe] = []

            if let l = subL, let r = subR, l.totalBits + r.totalBits < bestBits {
                bestBits = l.totalBits + r.totalBits
                bestAssign = .independent
                bestSubs = [l, r]
            }
            if let l = subL, let s = subS, l.totalBits + s.totalBits < bestBits {
                bestBits = l.totalBits + s.totalBits
                bestAssign = .leftSide
                bestSubs = [l, s]
            }
            if let s = subS, let r = subR, s.totalBits + r.totalBits < bestBits {
                bestBits = s.totalBits + r.totalBits
                bestAssign = .rightSide
                bestSubs = [s, r]
            }
            if let m = subM, let s = subS, m.totalBits + s.totalBits < bestBits {
                bestAssign = .midSide
                bestSubs = [m, s]
            }
            assignment = bestAssign
            chosenSubframes = bestSubs
        } else {
            assignment = .independent
            var subs: [EncodedSubframe] = []
            subs.reserveCapacity(chCount)
            var buf = [Int64](repeating: 0, count: length)
            for ch in 0..<chCount {
                for i in 0..<length {
                    buf[i] = Int64(audio.channels[ch][start + i])
                }
                subs.append(encodeSub(buf, bps: bps, config: config, sampleRate: audio.sampleRate, fast: false))
            }
            chosenSubframes = subs
        }

        var payloadWriter = BitWriter(capacity: length * chCount * ((bps + 7) / 8) / 2 + 32)
        for sub in chosenSubframes {
            sub.write(to: &payloadWriter)
        }
        payloadWriter.alignToByteWithZeros()

        let typeLabels = chosenSubframes.map { sub -> String in
            switch sub.payload {
            case .constant: return "constant"
            case .verbatim: return "verbatim"
            case .fixed(let order, _, _, _): return "fixed(\(order))"
            case .lpc(let qlp, _, _, _): return "lpc(\(qlp.order))"
            }
        }
        var cached = CachedSubframePayload(
            assignment: assignment,
            payloadBytes: payloadWriter.bytes,
            subframeTypes: typeLabels
        )
        if let previous, previous.payloadBytes.count <= cached.payloadBytes.count {
            cached = previous
        } else {
            cache.setOptimal(key, value: cached)
        }

        return wrapCachedFrame(
            payload: cached,
            plan: key,
            audio: audio,
            isVariable: isVariable,
            frameOrSampleNumber: frameOrSampleNumber,
            subset: config.subset
        )
    }

    private static func encodeSub(
        _ samples: [Int64],
        bps: Int,
        config: EncoderConfig,
        sampleRate: Int,
        fast: Bool
    ) -> EncodedSubframe {
        samples.withUnsafeBufferPointer { ptr in
            if fast {
                return SubframeEncoder.encodeFast(samples: ptr, count: samples.count, bps: bps, config: config, sampleRate: sampleRate)
            } else {
                return SubframeEncoder.encodeOptimal(samples: ptr, count: samples.count, bps: bps, config: config, sampleRate: sampleRate)
            }
        }
    }

    private static func appendStreamHeader(
        to out: inout [UInt8],
        minBlockSize: Int,
        maxBlockSize: Int,
        minFrameSize: Int,
        maxFrameSize: Int,
        sampleRate: Int,
        channels: Int,
        bps: Int,
        totalSamples: UInt64,
        md5: [UInt8],
        metadataBlocks: [FLACMetadataBlock] = []
    ) {
        let validMeta = metadataBlocks.filter { $0.isPreservableOnReencode && $0.payload.count <= 0xFFFFFF }
        var writer = BitWriter(capacity: 42)
        writer.writeBytes([0x66, 0x4C, 0x61, 0x43]) // "fLaC"
        writer.writeBits(validMeta.isEmpty ? 1 : 0, count: 1) // isLast
        writer.writeBits(0, count: 7) // block type 0 = STREAMINFO
        writer.writeBits(34, count: 24) // STREAMINFO length = 34 bytes

        writer.writeBits(UInt64(minBlockSize), count: 16)
        writer.writeBits(UInt64(maxBlockSize), count: 16)
        writer.writeBits(UInt64(minFrameSize), count: 24)
        writer.writeBits(UInt64(maxFrameSize), count: 24)
        writer.writeBits(UInt64(sampleRate), count: 20)
        writer.writeBits(UInt64(channels - 1), count: 3)
        writer.writeBits(UInt64(bps - 1), count: 5)
        writer.writeBits(totalSamples, count: 36)
        writer.writeBytes(md5)
        out.append(contentsOf: writer.finishBytes())
        for (idx, block) in validMeta.enumerated() {
            let isLast: UInt8 = (idx == validMeta.count - 1) ? 0x80 : 0x00
            let len = block.payload.count
            out.append(isLast | (block.type & 0x7F))
            out.append(UInt8((len >> 16) & 0xFF))
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
            out.append(contentsOf: block.payload)
        }
    }

    private static func blockSizeHeaderEncoding(_ blockSize: Int) -> (code: UInt8, extraBytes: [UInt8]) {
        switch blockSize {
        case 192: return (1, [])
        case 576: return (2, [])
        case 1152: return (3, [])
        case 2304: return (4, [])
        case 4608: return (5, [])
        case 256: return (8, [])
        case 512: return (9, [])
        case 1024: return (10, [])
        case 2048: return (11, [])
        case 4096: return (12, [])
        case 8192: return (13, [])
        case 16384: return (14, [])
        case 32768: return (15, [])
        default:
            let n = blockSize - 1
            if n <= 0xFF {
                return (6, [UInt8(n)])
            } else {
                return (7, [UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
            }
        }
    }

    private static func sampleRateHeaderEncoding(_ sr: Int, subset: Bool) -> (code: UInt8, extraBytes: [UInt8]) {
        switch sr {
        case 88200: return (1, [])
        case 176400: return (2, [])
        case 192000: return (3, [])
        case 8000: return (4, [])
        case 16000: return (5, [])
        case 22050: return (6, [])
        case 24000: return (7, [])
        case 32000: return (8, [])
        case 44100: return (9, [])
        case 48000: return (10, [])
        case 96000: return (11, [])
        default:
            if !subset {
                // Non-subset RFC 9639 streams with STREAMINFO can use code 0 (0 extra bytes per frame).
                return (0, [])
            }
            if sr % 1000 == 0 && sr / 1000 <= 255 {
                return (12, [UInt8(sr / 1000)])
            } else if sr <= 65535 {
                return (13, [UInt8((sr >> 8) & 0xFF), UInt8(sr & 0xFF)])
            } else if sr % 10 == 0 && sr / 10 <= 65535 {
                let v = sr / 10
                return (14, [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
            } else {
                return (0, [])
            }
        }
    }

    private static func bpsHeaderCode(_ bps: Int) -> UInt8 {
        switch bps {
        case 8: return 1
        case 12: return 2
        case 16: return 4
        case 20: return 5
        case 24: return 6
        case 32: return 7
        default: return 0
        }
    }

    private static func utf8Length(_ value: UInt64) -> Int {
        if value <= 0x7F { return 1 }
        if value <= 0x7FF { return 2 }
        if value <= 0xFFFF { return 3 }
        if value <= 0x1FFFFF { return 4 }
        if value <= 0x3FFFFFF { return 5 }
        if value <= 0x7FFFFFFF { return 6 }
        return 7
    }

    private static func frameHeaderSize(blockSize: Int, sampleRate: Int, frameOrSampleNumber: UInt64, subset: Bool) -> Int {
        let bs = blockSizeHeaderEncoding(blockSize)
        let sr = sampleRateHeaderEncoding(sampleRate, subset: subset)
        return 4 + utf8Length(frameOrSampleNumber) + bs.extraBytes.count + sr.extraBytes.count + 1
    }

    private static func writeFrameHeader(
        blockSize: Int,
        sampleRate: Int,
        channels: Int,
        bps: Int,
        assignment: ChannelAssignment,
        isVariable: Bool,
        frameOrSampleNumber: UInt64,
        subset: Bool,
        to writer: inout BitWriter
    ) {
        let bsEnc = blockSizeHeaderEncoding(blockSize)
        let srEnc = sampleRateHeaderEncoding(sampleRate, subset: subset)
        let chCode: UInt8 = (channels == 2 && assignment != .independent) ? assignment.rawValue : UInt8(channels - 1)
        let bpsCode = bpsHeaderCode(bps)

        var header = BitWriter(capacity: 16)
        header.writeByte(0xFF)
        header.writeByte(isVariable ? 0xF9 : 0xF8)
        header.writeByte((bsEnc.code << 4) | srEnc.code)
        header.writeByte((chCode << 4) | (bpsCode << 1))
        header.writeUTF8(frameOrSampleNumber)
        header.writeBytes(bsEnc.extraBytes)
        header.writeBytes(srEnc.extraBytes)

        let rawHeader = header.bytes
        let crc8 = FLACCRC.crc8(rawHeader)
        writer.writeBytes(rawHeader)
        writer.writeByte(crc8)
    }
}

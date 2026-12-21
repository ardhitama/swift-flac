import Foundation
#if canImport(CoreML)
import CoreML
#endif

/// Controls built-in differentiable / statistical ML optimizations inside the encoder.
public enum MLOptimizationMode: String, Sendable, CaseIterable {
    /// Enables Cholesky-whitened differentiable Rice-entropy optimization, spectral/stereo
    /// change-point detection, and adaptive feature guidance in `max` and `ultra` profiles.
    case auto
    /// Disables ML gradient optimization and adaptive advisor.
    case off
    /// Enables differentiable Rice-entropy optimization in `balanced`, `max`, and `ultra` profiles.
    case optimize
}

/// Scale-invariant statistical and spectral features extracted from an audio subframe.
/// Used by both the built-in `AdaptiveMLAdvisor` and optional external CoreML / neural models.
public struct SubframeFeatures: Sendable {
    public let blocksize: Int
    public let bitsPerSample: Int
    public let log2RMS: Double
    public let crestFactor: Double
    public let lag1Corr: Double
    public let lag2Corr: Double
    public let lag3Corr: Double
    public let lag4Corr: Double
    public let zeroCrossingRate: Double
    public let energyDecayRatio: Double
    public let smoothnessRatio: Double
    public let noiseLikeness: Double

    /// Fixed 12-element Float32 vector layout for external neural / CoreML models.
    public var featureVector: [Float] {
        [
            Float(log2(Double(max(1, blocksize))) / 16.0),
            Float(Double(bitsPerSample) / 32.0),
            Float(log2RMS / 32.0),
            Float(min(20.0, crestFactor) / 20.0),
            Float(lag1Corr),
            Float(lag2Corr),
            Float(lag3Corr),
            Float(lag4Corr),
            Float(zeroCrossingRate),
            Float(min(10.0, energyDecayRatio) / 10.0),
            Float(min(4.0, smoothnessRatio) / 4.0),
            Float(noiseLikeness),
        ]
    }

    public static func extract(samples: [Double], bps: Int) -> SubframeFeatures {
        let n = samples.count
        guard n >= 8 else {
            return SubframeFeatures(
                blocksize: n, bitsPerSample: bps, log2RMS: 0, crestFactor: 1,
                lag1Corr: 0, lag2Corr: 0, lag3Corr: 0, lag4Corr: 0,
                zeroCrossingRate: 0, energyDecayRatio: 1, smoothnessRatio: 1, noiseLikeness: 1
            )
        }

        var sumSq = 0.0
        var peak = 0.0
        var r1 = 0.0, r2 = 0.0, r3 = 0.0, r4 = 0.0
        var zc = 0
        var d2Sum = 0.0

        samples.withUnsafeBufferPointer { ptr in
            let x = ptr.baseAddress!
            var prev = x[0]
            sumSq += prev * prev
            peak = abs(prev)
            for i in 1..<n {
                let v = x[i]
                sumSq += v * v
                let av = abs(v)
                if av > peak { peak = av }
                r1 += v * prev
                if i >= 2 {
                    r2 += v * x[i - 2]
                    d2Sum += abs(v - 2.0 * prev + x[i - 2])
                }
                if i >= 3 { r3 += v * x[i - 3] }
                if i >= 4 { r4 += v * x[i - 4] }
                if (v >= 0 && prev < 0) || (v < 0 && prev >= 0) { zc += 1 }
                prev = v
            }
        }

        let meanSq = sumSq / Double(n)
        let rms = meanSq.squareRoot()
        let log2RMS = rms > 0 ? log2(rms) : 0.0
        let crest = rms > 1e-9 ? peak / rms : 1.0
        let denom = max(1e-12, sumSq)
        let c1 = max(-1.0, min(1.0, r1 / denom))
        let c2 = max(-1.0, min(1.0, r2 / denom))
        let c3 = max(-1.0, min(1.0, r3 / denom))
        let c4 = max(-1.0, min(1.0, r4 / denom))
        let zcr = Double(zc) / Double(n - 1)
        let smooth = rms > 1e-9 ? (d2Sum / Double(max(1, n - 2))) / rms : 0.0

        // Compare RMS of first quarter vs last quarter to detect non-stationary decays/attacks.
        let q = max(1, n / 4)
        var q1Sq = 0.0
        var q4Sq = 0.0
        for i in 0..<q {
            let a = samples[i]
            let b = samples[n - q + i]
            q1Sq += a * a
            q4Sq += b * b
        }
        let rms1 = (q1Sq / Double(q)).squareRoot()
        let rms4 = (q4Sq / Double(q)).squareRoot()
        let decay = (max(rms1, rms4) + 1.0) / (min(rms1, rms4) + 1.0)

        // Low lag-1..4 predictability + high ZCR indicates near-white noise.
        let maxAbsLag = max(max(abs(c1), abs(c2)), max(abs(c3), abs(c4)))
        let noise = max(0.0, min(1.0, 1.0 - maxAbsLag * maxAbsLag))

        return SubframeFeatures(
            blocksize: n,
            bitsPerSample: bps,
            log2RMS: log2RMS,
            crestFactor: crest,
            lag1Corr: c1,
            lag2Corr: c2,
            lag3Corr: c3,
            lag4Corr: c4,
            zeroCrossingRate: zcr,
            energyDecayRatio: decay,
            smoothnessRatio: smooth,
            noiseLikeness: noise
        )
    }
}

/// Guidance returned by an `MLAdvisor` to steer encoder search effort without compromising losslessness.
public struct SubframeAdvice: Sendable {
    public let prioritizeZeroShift: Bool
    public let enableGradientRiceOptimization: Bool
    public let skipDeepLPC: Bool
    public let preferredOrders: [Int]
    public let gradientSteps: Int

    public init(
        prioritizeZeroShift: Bool = false,
        enableGradientRiceOptimization: Bool = true,
        skipDeepLPC: Bool = false,
        preferredOrders: [Int] = [],
        gradientSteps: Int = 24
    ) {
        self.prioritizeZeroShift = prioritizeZeroShift
        self.enableGradientRiceOptimization = enableGradientRiceOptimization
        self.skipDeepLPC = skipDeepLPC
        self.preferredOrders = preferredOrders
        self.gradientSteps = gradientSteps
    }
}

/// Protocol enabling custom statistical, neural, or CoreML models to advise the lossless FLAC encoder.
/// Implementations only steer candidate selection and optimization budget; all output streams remain
/// strictly bit-exact lossless RFC 9639 FLAC.
public protocol MLAdvisor: Sendable {
    func adviseSubframe(features: SubframeFeatures, maxLPCOrder: Int, profile: CompressionProfile) -> SubframeAdvice
}

/// Built-in zero-dependency statistical feature advisor.
/// Recognizes smooth/quiet signals (broadening exact zero-shift integer LPC search),
/// tonal/structured signals (allocating Cholesky-whitened Rice-entropy optimization steps),
/// and incompressible white noise (avoiding wasted deep search when verbatim dominates).
public struct AdaptiveMLAdvisor: MLAdvisor, Sendable {
    public init() {}

    public func adviseSubframe(
        features: SubframeFeatures,
        maxLPCOrder: Int,
        profile: CompressionProfile
    ) -> SubframeAdvice {
        // Detect near-incompressible white noise: negligible correlation across lags 1..4 and high energy.
        let isLikelyWhiteNoise = features.noiseLikeness > 0.996
            && features.blocksize >= 1024
            && features.log2RMS > Double(features.bitsPerSample) - 4.0
            && features.energyDecayRatio < 1.25
        if isLikelyWhiteNoise {
            return SubframeAdvice(
                prioritizeZeroShift: false,
                enableGradientRiceOptimization: false,
                skipDeepLPC: true,
                preferredOrders: [],
                gradientSteps: 0
            )
        }

        // Smooth or quiet signals suffer heavily from right-shift floor truncation bias;
        // exact zero-shift / low-shift integer predictors routinely save 0.3..1.0 bit/sample.
        let prioritizeZeroShift = features.smoothnessRatio < 0.35
            || features.log2RMS < 8.5
            || features.lag1Corr > 0.96

        let isArchival = (profile == .max || profile == .ultra)
        let gradSteps: Int
        if !isArchival {
            gradSteps = 14
        } else if profile == .ultra {
            // Allocate more steps on large, structured, or decaying blocks where Rice entropy differs from L2.
            gradSteps = (features.blocksize >= 4096 || features.energyDecayRatio > 1.8) ? 28 : 20
        } else {
            gradSteps = 18
        }

        var preferred: [Int] = []
        if prioritizeZeroShift {
            preferred.append(contentsOf: [3, 4, 6].filter { $0 <= maxLPCOrder })
        }
        if features.noiseLikeness < 0.15 && maxLPCOrder >= 16 && features.blocksize >= 2048 {
            preferred.append(maxLPCOrder)
        }

        return SubframeAdvice(
            prioritizeZeroShift: prioritizeZeroShift,
            enableGradientRiceOptimization: true,
            skipDeepLPC: false,
            preferredOrders: preferred,
            gradientSteps: gradSteps
        )
    }
}

#if canImport(CoreML)
/// CoreML-backed `MLAdvisor` that runs a compiled `.mlmodelc` or `.mlpackage` model on Apple Silicon
/// (Apple Neural Engine / GPU / CPU via `MLComputeUnits.all`) with automatic fallback to `AdaptiveMLAdvisor`.
///
/// Expected model contract:
/// - Input: 12-element Float32 `MLMultiArray` matching `SubframeFeatures.featureVector` (named `"features"`
///   or the model's first multi-array input).
/// - Output: Float32 `MLMultiArray` of 3..4 scores `[zeroShiftProb, gradOptProb, skipDeepProb, orderRatio?]`.
public final class CoreMLAdvisor: MLAdvisor, @unchecked Sendable {
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let fallback = AdaptiveMLAdvisor()

    public init(modelURL: URL, computeUnits: MLComputeUnits = .all) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits

        let compiledURL: URL
        if modelURL.pathExtension == "mlmodelc" {
            compiledURL = modelURL
        } else {
            compiledURL = try MLModel.compileModel(at: modelURL)
        }
        let loaded = try MLModel(contentsOf: compiledURL, configuration: config)
        self.model = loaded

        let desc = loaded.modelDescription
        if desc.inputDescriptionsByName["features"] != nil {
            self.inputName = "features"
        } else if let firstArr = desc.inputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key {
            self.inputName = firstArr
        } else if let anyIn = desc.inputDescriptionsByName.keys.first {
            self.inputName = anyIn
        } else {
            throw NSError(domain: "SwiftFLAC.CoreMLAdvisor", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "CoreML model has no inputs"])
        }

        if let firstOut = desc.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key {
            self.outputName = firstOut
        } else if let anyOut = desc.outputDescriptionsByName.keys.first {
            self.outputName = anyOut
        } else {
            throw NSError(domain: "SwiftFLAC.CoreMLAdvisor", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "CoreML model has no outputs"])
        }
    }

    public func adviseSubframe(
        features: SubframeFeatures,
        maxLPCOrder: Int,
        profile: CompressionProfile
    ) -> SubframeAdvice {
        let base = fallback.adviseSubframe(features: features, maxLPCOrder: maxLPCOrder, profile: profile)
        let vec = features.featureVector
        guard let arr = try? MLMultiArray(shape: [NSNumber(value: vec.count)], dataType: .float32) else {
            return base
        }
        for i in 0..<vec.count { arr[i] = NSNumber(value: vec[i]) }
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: arr]),
              let result = try? model.prediction(from: provider),
              let outArr = result.featureValue(for: outputName)?.multiArrayValue,
              outArr.count >= 3
        else {
            return base
        }

        let zeroShiftScore = outArr[0].doubleValue
        let gradOptScore = outArr[1].doubleValue
        let skipDeepScore = outArr[2].doubleValue
        var preferred = base.preferredOrders
        if outArr.count >= 4 {
            let predOrder = Int((outArr[3].doubleValue * Double(maxLPCOrder)).rounded())
            if predOrder >= 1 && predOrder <= maxLPCOrder && !preferred.contains(predOrder) {
                preferred.append(predOrder)
            }
        }
        return SubframeAdvice(
            prioritizeZeroShift: zeroShiftScore > 0.5 || base.prioritizeZeroShift,
            enableGradientRiceOptimization: gradOptScore > 0.35,
            skipDeepLPC: skipDeepScore > 0.85,
            preferredOrders: preferred,
            gradientSteps: base.gradientSteps
        )
    }
}
#endif

/// Differentiable Rice-entropy LPC optimization and spectral/stereo model-change segmentation.
public enum MLOptimizer {
    public struct GradientLPCResult: Sendable {
        public let models: [[Double]]
        public let fisherFactor: [Double]?
        public let matrixA: [Double]
        public let rhsB: [Double]

        public init(models: [[Double]], fisherFactor: [Double]?, matrixA: [Double] = [], rhsB: [Double] = []) {
            self.models = models
            self.fisherFactor = fisherFactor
            self.matrixA = matrixA
            self.rhsB = rhsB
        }
    }

    /// Optimizes continuous LPC coefficients directly for a smooth differentiable surrogate of
    /// FLAC's exact partitioned-Rice / escape negative log-likelihood using Cholesky-whitened Adam.
    ///
    /// Why Cholesky whitening (`z = L^T a`) matters:
    /// For tonal audio, `X^T X = L L^T` routinely has condition number `10^8..10^12`, causing ordinary
    /// gradient descent / Adam to stall. Transforming to `z = L^T a` makes the L2 Hessian the identity
    /// matrix (`cond = 1`), enabling rapid convergence in 15..30 steps directly on the non-convex
    /// partitioned-Rice entropy landscape.
    public static func optimizeLPCForRiceEntropy(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        initialCoeffs: [Double],
        choleskyFactor: [Double],
        maxPartitionOrder: Int,
        allowEscape: Bool,
        steps: Int = 24,
        accelMode: AccelerationMode = .auto,
        trackRiceCost: Bool = false
    ) -> GradientLPCResult {
        let p = initialCoeffs.count
        let rCount = n - p
        let stride = Int(Double(choleskyFactor.count).squareRoot())
        guard p >= 2, rCount >= 32, steps >= 4,
              stride >= p, choleskyFactor.count == stride * stride,
              let sBase = samples.baseAddress
        else {
            return GradientLPCResult(models: [], fisherFactor: nil)
        }

        // Verify Cholesky diagonal is strictly positive for prefix `p`.
        for i in 0..<p {
            let d = choleskyFactor[i * stride + i]
            if d <= 1e-12 || !d.isFinite {
                return GradientLPCResult(models: [], fisherFactor: nil)
            }
        }

        var xd = [Double](repeating: 0, count: n)
        for i in 0..<n { xd[i] = Double(sBase[i]) }

        // Helper: z = L^T * a (upper triangular multiply).
        func toWhitened(_ a: [Double]) -> [Double] {
            var z = [Double](repeating: 0, count: p)
            for i in 0..<p {
                var sum = 0.0
                for k in i..<p {
                    sum += choleskyFactor[k * stride + i] * a[k]
                }
                z[i] = sum
            }
            return z
        }

        // Helper: solve L^T * a = z (back substitution).
        func fromWhitened(_ z: [Double]) -> [Double]? {
            var a = [Double](repeating: 0, count: p)
            for i in Swift.stride(from: p - 1, through: 0, by: -1) {
                var sum = z[i]
                for k in (i + 1)..<p {
                    sum -= choleskyFactor[k * stride + i] * a[k]
                }
                let v = sum / choleskyFactor[i * stride + i]
                if !v.isFinite { return nil }
                a[i] = v
            }
            return a
        }

        // Helper: solve L * gz = ga (forward substitution, transforms gradient into whitened coordinates).
        func whitenGradient(_ ga: [Double]) -> [Double] {
            var gz = [Double](repeating: 0, count: p)
            for i in 0..<p {
                var sum = ga[i]
                for k in 0..<i {
                    sum -= choleskyFactor[i * stride + k] * gz[k]
                }
                gz[i] = sum / choleskyFactor[i * stride + i]
            }
            return gz
        }

        var a = initialCoeffs
        var z = toWhitened(a)
        var signedRes = [Double](repeating: 0, count: rCount)
        var absRes = [Double](repeating: 0, count: rCount)
        var intRes = [Int32](repeating: 0, count: rCount)
        var dLoss = [Double](repeating: 0, count: rCount)
        var gradA = [Double](repeating: 0, count: p)

        // Initial residual scale sets the natural whitened learning rate.
        let initAbsSum = xd.withUnsafeBufferPointer { xPtr in
            a.withUnsafeBufferPointer { cPtr in
                HardwareAccel.computeFloatPredictionResiduals(
                    x: xPtr.baseAddress!, count: n, coeffs: cPtr.baseAddress!, order: p,
                    residuals: &signedRes, absResiduals: &absRes, mode: accelMode
                )
            }
        }
        let initMeanAbs = initAbsSum / Double(rCount)
        guard initMeanAbs > 1e-4 else {
            return GradientLPCResult(models: [], fisherFactor: nil)
        }

        // In whitened coordinates z = L^T a, ||X * da||_2 = ||dz||_2.
        // Typical residual norm is ~ sqrt(rCount) * initMeanAbs, so a natural initial step in z is
        // proportional to sqrt(rCount) * initMeanAbs / sqrt(p) * 0.015.
        let baseLR = max(1e-3, (Double(rCount).squareRoot() * initMeanAbs / Double(p).squareRoot()) * 0.018)

        // Active exact FLAC partition layout updated in EM outer steps.
        var activeEncoding: ResidualEncoding? = nil
        var activePartCount = 1
        var activePartWidth = n
        var partWeights = [Double](repeating: 1.0, count: 1)
        var partEps = [Double](repeating: 1.0, count: 1)
        var partEscaped = [Bool](repeating: false, count: 1)
        var partMaxAbs = [Double](repeating: 1.0, count: 1)

        var lowestRiceCost = Int.max
        var lowestRateModel: [Double] = []
        func refreshPartitionLayout() {
            var overflow = false
            for i in 0..<rCount {
                // FLAC subtracts floor(prediction) from an integer sample.
                // Before coefficient quantization this is ceil(sample - prediction).
                let r = signedRes[i].rounded(trackRiceCost ? .up : .toNearestOrAwayFromZero)
                if !r.isFinite || r <= Double(Int32.min) || r > Double(Int32.max) {
                    overflow = true
                    break
                }
                intRes[i] = Int32(r)
            }
            guard !overflow else { return }
            let enc = intRes.withUnsafeBufferPointer { rPtr in
                RiceCoder.optimize(
                    residuals: rPtr,
                    blocksize: n,
                    predictorOrder: p,
                    maxPartitionOrder: min(maxPartitionOrder, 10),
                    allowEscape: allowEscape
                )
            }
            if trackRiceCost && enc.totalBits < lowestRiceCost {
                lowestRiceCost = enc.totalBits
                lowestRateModel = a
            }
            activeEncoding = enc
            activePartCount = 1 << enc.partitionOrder
            activePartWidth = n >> enc.partitionOrder
            let escParam = enc.isRice2 ? 31 : 15
            partWeights = [Double](repeating: 1.0, count: activePartCount)
            partEps = [Double](repeating: 1.0, count: activePartCount)
            partEscaped = [Bool](repeating: false, count: activePartCount)
            partMaxAbs = [Double](repeating: 1.0, count: activePartCount)

            for m in 0..<activePartCount {
                let rp = enc.partitions[m]
                let lo = max(0, m * activePartWidth - p)
                let hi = (m + 1) * activePartWidth - p
                var segAbs = 0.0
                var segMax = 1.0
                for idx in lo..<hi {
                    let ar = absRes[idx]
                    segAbs += ar
                    if ar > segMax { segMax = ar }
                }
                let segMean = segAbs / Double(max(1, hi - lo))
                partMaxAbs[m] = segMax
                if rp.parameter == escParam {
                    partEscaped[m] = true
                    partWeights[m] = 1.0 / max(1.0, segMax)
                    partEps[m] = max(0.5, 0.1 * segMax)
                } else {
                    partEscaped[m] = false
                    // Blend exact Rice step 2^k with empirical partition scale for smooth Laplace NLL.
                    let riceScale = Double(1 << min(rp.parameter, 24))
                    let effScale = max(1.0, 0.5 * riceScale + 0.5 * max(segMean, initMeanAbs * 0.05))
                    partWeights[m] = 1.0 / effScale
                    partEps[m] = max(0.25, 0.12 * effScale)
                }
            }
        }

        var m1 = [Double](repeating: 0, count: p)
        var m2 = [Double](repeating: 0, count: p)
        let beta1 = 0.85
        let beta2 = 0.99
        let adamEps = 1e-12

        var bestLoss = Double.infinity
        var bestA = a
        var snapshots: [[Double]] = []
        snapshots.reserveCapacity(4)

        for step in 0..<steps {
            let absSum = xd.withUnsafeBufferPointer { xPtr in
                a.withUnsafeBufferPointer { cPtr in
                    HardwareAccel.computeFloatPredictionResiduals(
                        x: xPtr.baseAddress!, count: n, coeffs: cPtr.baseAddress!, order: p,
                        residuals: &signedRes, absResiduals: &absRes, mode: accelMode
                    )
                }
            }
            if absSum <= 1e-6 { break }

            if step % (trackRiceCost ? 4 : 8) == 0 {
                refreshPartitionLayout()
            }

            // Evaluate smooth partitioned-Rice loss and its exact per-sample derivative dLoss/dr_i.
            var totalLoss = 0.0
            if activeEncoding != nil && activePartCount > 1 {
                for m in 0..<activePartCount {
                    let lo = max(0, m * activePartWidth - p)
                    let hi = (m + 1) * activePartWidth - p
                    let w = partWeights[m]
                    let eps = partEps[m]
                    if partEscaped[m] {
                        // Smooth L4 / near-L_inf surrogate for escaped partitions: focus on peak outlier!
                        let invPeak = 1.0 / max(1.0, partMaxAbs[m])
                        for idx in lo..<hi {
                            let r = signedRes[idx]
                            let u = r * invPeak
                            let u2 = u * u
                            totalLoss += 0.25 * u2 * u2
                            dLoss[idx] = u2 * u * invPeak
                        }
                    } else {
                        let eps2 = eps * eps
                        for idx in lo..<hi {
                            let r = signedRes[idx]
                            let denom = (r * r + eps2).squareRoot()
                            totalLoss += w * denom
                            dLoss[idx] = w * (r / denom)
                        }
                    }
                }
            } else {
                // Single-partition smooth asymmetric Charbonnier-L1 + mild Cauchy log-tail.
                let curMean = absSum / Double(rCount)
                let eps = max(0.35, 0.10 * curMean)
                let eps2 = eps * eps
                let w = 1.0 / max(1.0, curMean)
                for idx in 0..<rCount {
                    let r = signedRes[idx]
                    let denom = (r * r + eps2).squareRoot()
                    totalLoss += w * denom
                    dLoss[idx] = w * (r / denom)
                }
            }

            if totalLoss < bestLoss {
                bestLoss = totalLoss
                bestA = a
            }
            if step == steps / 2 {
                snapshots.append(bestA)
            }

            // Compute exact gradient in a-space via Accelerate, then whiten into z-space.
            xd.withUnsafeBufferPointer { xPtr in
                dLoss.withUnsafeBufferPointer { dlPtr in
                    HardwareAccel.computeLagGradient(
                        x: xPtr.baseAddress!, count: n, order: p,
                        dLoss: dlPtr.baseAddress!, into: &gradA, mode: accelMode
                    )
                }
            }
            let gz = whitenGradient(gradA)

            // Cosine-annealed Adam step in whitened coordinates.
            let progress = Double(step) / Double(max(1, steps - 1))
            let lr = baseLR * (0.15 + 0.85 * 0.5 * (1.0 + cos(.pi * progress)))
            let b1Corr = 1.0 - pow(beta1, Double(step + 1))
            let b2Corr = 1.0 - pow(beta2, Double(step + 1))

            var zNext = z
            for j in 0..<p {
                let g = gz[j]
                if !g.isFinite { continue }
                m1[j] = beta1 * m1[j] + (1.0 - beta1) * g
                m2[j] = beta2 * m2[j] + (1.0 - beta2) * g * g
                let mHat = m1[j] / b1Corr
                let vHat = m2[j] / b2Corr
                zNext[j] -= lr * mHat / (vHat.squareRoot() + adamEps)
            }

            guard let aNext = fromWhitened(zNext) else { break }
            let maxTap = aNext.reduce(0.0) { max($0, abs($1)) }
            if maxTap > 200.0 { break }
            z = zNext
            a = aNext
        }

        // Collect final and best continuous trajectories.
        var models: [[Double]] = snapshots
        models.append(bestA)
        if !lowestRateModel.isEmpty && !models.contains(lowestRateModel) {
            models.append(lowestRateModel)
        }
        if a != bestA {
            models.append(a)
        }

        // Compute converged Rice-Fisher weighted Cholesky factor L_W = chol(X^T diag(w) X)
        // using AMX `cblas_dsyrk` so lattice quantization rounds in the exact Rice-entropy metric!
        var fisherFactor: [Double]? = nil
        var fisherA: [Double] = []
        var fisherB: [Double] = []
        let _ = xd.withUnsafeBufferPointer { xPtr in
            bestA.withUnsafeBufferPointer { cPtr in
                HardwareAccel.computeFloatPredictionResiduals(
                    x: xPtr.baseAddress!, count: n, coeffs: cPtr.baseAddress!, order: p,
                    residuals: &signedRes, absResiduals: &absRes, mode: accelMode
                )
            }
        }
        var weights = [Double](repeating: 1.0, count: rCount)
        if activeEncoding != nil && activePartCount > 1 {
            for m in 0..<activePartCount {
                let lo = max(0, m * activePartWidth - p)
                let hi = (m + 1) * activePartWidth - p
                let w = partWeights[m]
                let eps = partEps[m]
                let eps2 = eps * eps
                for idx in lo..<hi {
                    let r = absRes[idx]
                    weights[idx] = w / (r * r + eps2).squareRoot()
                }
            }
        } else {
            let eps = max(0.35, 0.12 * initMeanAbs)
            let eps2 = eps * eps
            for idx in 0..<rCount {
                let r = absRes[idx]
                weights[idx] = 1.0 / (r * r + eps2).squareRoot()
            }
        }
        var A = [Double](repeating: 0, count: p * p)
        var b = [Double](repeating: 0, count: p)
        xd.withUnsafeBufferPointer { xPtr in
            weights.withUnsafeBufferPointer { wPtr in
                HardwareAccel.accumulateWeightedNormalEquations(
                    x: xPtr.baseAddress!, count: n, order: p, weights: wPtr.baseAddress!,
                    matrixA: &A, rhsB: &b, mode: accelMode
                )
            }
        }
        if let solved = LPCSolver.solveSPDWithFactor(matrix: A, rhs: b, order: p) {
            fisherFactor = solved.factor
            fisherA = A
            fisherB = b
            if solved.x.reduce(0.0, { max($0, abs($1)) }) <= 200.0 {
                models.append(solved.x)
            }
        }

        return GradientLPCResult(models: models, fisherFactor: fisherFactor, matrixA: fisherA, rhsB: fisherB)
    }

    /// Cholesky-whitened Quasi-Newton L-BFGS (m=6) directly minimizing the smooth geometric-mean
    /// partitioned-Rice NLL `F(z) = sum_m |P_m| * ln((1/|P_m|) * sum_{i in P_m} sqrt(r_i^2 + eps^2))`
    /// with Armijo backtracking line search. Guarantees monotonic descent with zero LR tuning and
    /// produces a converged Rice-Fisher `(matrixA, rhsB, fisherFactor)` for Box-QP & lattice quantization.
    public static func optimizeLPCWhitenedLBFGS(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        initialCoeffs: [Double],
        choleskyFactor: [Double],
        partWidth: Int = 128,
        steps: Int = 16,
        accelMode: AccelerationMode = .auto
    ) -> GradientLPCResult {
        let p = initialCoeffs.count
        let rCount = n - p
        let stride = Int(Double(choleskyFactor.count).squareRoot())
        guard p >= 2, rCount >= 64, steps >= 3,
              stride >= p, choleskyFactor.count == stride * stride,
              let sBase = samples.baseAddress
        else {
            return GradientLPCResult(models: [], fisherFactor: nil)
        }
        for i in 0..<p {
            let d = choleskyFactor[i * stride + i]
            if d <= 1e-12 || !d.isFinite { return GradientLPCResult(models: [], fisherFactor: nil) }
        }

        var xd = [Double](repeating: 0, count: n)
        for i in 0..<n { xd[i] = Double(sBase[i]) }

        func toZ(_ a: [Double]) -> [Double] {
            var z = [Double](repeating: 0, count: p)
            for i in 0..<p {
                var s = 0.0
                for k in i..<p { s += choleskyFactor[k * stride + i] * a[k] }
                z[i] = s
            }
            return z
        }
        func fromZ(_ z: [Double]) -> [Double]? {
            var a = [Double](repeating: 0, count: p)
            for i in Swift.stride(from: p - 1, through: 0, by: -1) {
                var s = z[i]
                for k in (i + 1)..<p { s -= choleskyFactor[k * stride + i] * a[k] }
                let v = s / choleskyFactor[i * stride + i]
                if !v.isFinite { return nil }
                a[i] = v
            }
            return a
        }
        func whitenGrad(_ ga: [Double]) -> [Double] {
            var gz = [Double](repeating: 0, count: p)
            for i in 0..<p {
                var s = ga[i]
                for k in 0..<i { s -= choleskyFactor[i * stride + k] * gz[k] }
                gz[i] = s / choleskyFactor[i * stride + i]
            }
            return gz
        }

        var signedRes = [Double](repeating: 0, count: rCount)
        var absRes = [Double](repeating: 0, count: rCount)
        var dLoss = [Double](repeating: 0, count: rCount)
        var gradA = [Double](repeating: 0, count: p)

        let pw = max(32, min(partWidth, max(32, n / 2)))
        let partCount = max(1, (n + pw - 1) / pw)
        let initAbsSum = xd.withUnsafeBufferPointer { xp in
            initialCoeffs.withUnsafeBufferPointer { cp in
                HardwareAccel.computeFloatPredictionResiduals(
                    x: xp.baseAddress!, count: n, coeffs: cp.baseAddress!, order: p,
                    residuals: &signedRes, absResiduals: &absRes, mode: accelMode
                )
            }
        }
        let initMean = initAbsSum / Double(rCount)
        guard initMean > 1e-4 else { return GradientLPCResult(models: [], fisherFactor: nil) }
        let eps = max(0.5, min(4.0, initMean * 0.04))
        let eps2 = eps * eps
        let floorMean = max(1.0, initMean * 0.04)

        func evalObjAndGrad(_ a: [Double]) -> (loss: Double, gz: [Double]) {
            _ = xd.withUnsafeBufferPointer { xp in
                a.withUnsafeBufferPointer { cp in
                    HardwareAccel.computeFloatPredictionResiduals(
                        x: xp.baseAddress!, count: n, coeffs: cp.baseAddress!, order: p,
                        residuals: &signedRes, absResiduals: &absRes, mode: accelMode
                    )
                }
            }
            var totalLoss = 0.0
            for m in 0..<partCount {
                let lo = max(0, m * pw - p)
                let hi = min(rCount, (m + 1) * pw - p)
                guard hi > lo else { continue }
                let cnt = Double(hi - lo)
                var segSum = 0.0
                for idx in lo..<hi {
                    let r = signedRes[idx]
                    segSum += (r * r + eps2).squareRoot()
                }
                let meanS = max(floorMean, segSum / cnt)
                totalLoss += cnt * log(meanS)
                let invMean = 1.0 / meanS
                for idx in lo..<hi {
                    let r = signedRes[idx]
                    dLoss[idx] = invMean * (r / (r * r + eps2).squareRoot())
                }
            }
            xd.withUnsafeBufferPointer { xp in
                dLoss.withUnsafeBufferPointer { dp in
                    HardwareAccel.computeLagGradient(
                        x: xp.baseAddress!, count: n, order: p,
                        dLoss: dp.baseAddress!, into: &gradA, mode: accelMode
                    )
                }
            }
            return (totalLoss, whitenGrad(gradA))
        }

        var a = initialCoeffs
        var z = toZ(a)
        var (loss, g) = evalObjAndGrad(a)
        var bestA = a
        var bestLoss = loss

        let mHist = 6
        var sHist: [[Double]] = []
        var yHist: [[Double]] = []
        var rhoHist: [Double] = []

        for _ in 0..<steps {
            var q = g
            let kCount = sHist.count
            var alpha = [Double](repeating: 0, count: kCount)
            for i in Swift.stride(from: kCount - 1, through: 0, by: -1) {
                var dot = 0.0
                for j in 0..<p { dot += sHist[i][j] * q[j] }
                alpha[i] = rhoHist[i] * dot
                for j in 0..<p { q[j] -= alpha[i] * yHist[i][j] }
            }
            let gamma: Double
            if kCount > 0 {
                var sy = 0.0, yy = 0.0
                for j in 0..<p {
                    sy += sHist[kCount - 1][j] * yHist[kCount - 1][j]
                    yy += yHist[kCount - 1][j] * yHist[kCount - 1][j]
                }
                gamma = (yy > 1e-18 && sy > 0) ? (sy / yy) : 1.0
            } else {
                var gNormSq = 0.0
                for j in 0..<p { gNormSq += g[j] * g[j] }
                let scaleZ = Double(rCount).squareRoot() * initMean / Double(p).squareRoot()
                gamma = gNormSq > 1e-12 ? (scaleZ * 0.05 / gNormSq.squareRoot()) : 1.0
            }
            var r = q.map { $0 * gamma }
            for i in 0..<kCount {
                var dot = 0.0
                for j in 0..<p { dot += yHist[i][j] * r[j] }
                let beta = rhoHist[i] * dot
                for j in 0..<p { r[j] += sHist[i][j] * (alpha[i] - beta) }
            }
            var dg = 0.0
            for j in 0..<p { dg -= r[j] * g[j] }
            if !dg.isFinite || dg >= 0.0 { break }

            var stepLen = 1.0
            var accepted = false
            var zNext = z
            var aNext = a
            var lossNext = loss
            var gNext = g
            for _ in 0..<7 {
                for j in 0..<p { zNext[j] = z[j] - stepLen * r[j] }
                if let candA = fromZ(zNext), candA.reduce(0.0, { max($0, abs($1)) }) <= 200.0 {
                    let ev = evalObjAndGrad(candA)
                    if ev.loss.isFinite && ev.loss <= loss + 1e-4 * stepLen * dg {
                        aNext = candA; lossNext = ev.loss; gNext = ev.gz
                        accepted = true
                        break
                    }
                }
                stepLen *= 0.4
            }
            if !accepted { break }

            var sVec = [Double](repeating: 0, count: p)
            var yVec = [Double](repeating: 0, count: p)
            var sy = 0.0
            for j in 0..<p {
                sVec[j] = zNext[j] - z[j]
                yVec[j] = gNext[j] - g[j]
                sy += sVec[j] * yVec[j]
            }
            if sy > 1e-12 {
                if sHist.count == mHist {
                    sHist.removeFirst(); yHist.removeFirst(); rhoHist.removeFirst()
                }
                sHist.append(sVec); yHist.append(yVec); rhoHist.append(1.0 / sy)
            }
            z = zNext; a = aNext; loss = lossNext; g = gNext
            if loss < bestLoss { bestLoss = loss; bestA = a }
        }

        // Build converged Fisher normal matrix + Cholesky factor at bestA.
        _ = xd.withUnsafeBufferPointer { xp in
            bestA.withUnsafeBufferPointer { cp in
                HardwareAccel.computeFloatPredictionResiduals(
                    x: xp.baseAddress!, count: n, coeffs: cp.baseAddress!, order: p,
                    residuals: &signedRes, absResiduals: &absRes, mode: accelMode
                )
            }
        }
        var weights = [Double](repeating: 1.0, count: rCount)
        for m in 0..<partCount {
            let lo = max(0, m * pw - p)
            let hi = min(rCount, (m + 1) * pw - p)
            guard hi > lo else { continue }
            var segSum = 0.0
            for idx in lo..<hi { segSum += absRes[idx] }
            let meanS = max(floorMean, segSum / Double(hi - lo))
            let invMean = 1.0 / meanS
            for idx in lo..<hi {
                let rr = absRes[idx]
                weights[idx] = invMean / (rr * rr + eps2).squareRoot()
            }
        }
        var A = [Double](repeating: 0, count: p * p)
        var b = [Double](repeating: 0, count: p)
        xd.withUnsafeBufferPointer { xp in
            weights.withUnsafeBufferPointer { wp in
                HardwareAccel.accumulateWeightedNormalEquations(
                    x: xp.baseAddress!, count: n, order: p, weights: wp.baseAddress!,
                    matrixA: &A, rhsB: &b, mode: accelMode
                )
            }
        }
        var models = [bestA]
        if let solved = LPCSolver.solveSPDWithFactor(matrix: A, rhs: b, order: p) {
            if solved.x.reduce(0.0, { max($0, abs($1)) }) <= 200.0 && solved.x != bestA {
                models.append(solved.x)
            }
            return GradientLPCResult(models: models, fisherFactor: solved.factor, matrixA: A, rhsB: b)
        }
        return GradientLPCResult(models: models, fisherFactor: nil)
    }

    /// Detects structural AR spectral regime transitions and stereo-correlation shifts across the audio
    /// stream using sliding-window GLR (Generalized Likelihood Ratio) log-prediction-error divergence.
    /// Catches timbre/pitch/decay/stereo-image boundaries missed by raw amplitude jump detectors.
    public static func detectSpectralChangePoints(
        audio: AudioBuffer,
        maxCount: Int,
        accelMode: AccelerationMode = .auto
    ) -> [Int] {
        let total = audio.frameCount
        let win = 512
        guard total >= win * 4, maxCount > 0 else { return [] }

        let numWins = total / win
        let arOrder = 8
        let chCount = audio.channelCount

        // Precompute mono/sum signal and stereo side ratio per window.
        var mono = [Double](repeating: 0, count: total)
        if chCount == 1 {
            let c0 = audio.channels[0]
            for i in 0..<total { mono[i] = Double(c0[i]) }
        } else {
            let inv = 1.0 / Double(chCount)
            for ch in 0..<chCount {
                let c = audio.channels[ch]
                for i in 0..<total { mono[i] += Double(c[i]) * inv }
            }
        }

        let hann = ApodizationWindow.hann.cachedWeights(count: win)
        final class LockedDoubles: @unchecked Sendable {
            private let lock = NSLock()
            var logErr: [Double]
            var lag1: [Double]
            var lag2: [Double]
            var sideRatio: [Double]
            init(count: Int) {
                logErr = [Double](repeating: 0, count: count)
                lag1 = [Double](repeating: 0, count: count)
                lag2 = [Double](repeating: 0, count: count)
                sideRatio = [Double](repeating: 0, count: count)
            }
            func writeSlice(_ lo: Int, _ e: [Double], _ l1: [Double], _ l2: [Double], _ sr: [Double]) {
                lock.lock()
                for i in 0..<e.count {
                    logErr[lo + i] = e[i]
                    lag1[lo + i] = l1[i]
                    lag2[lo + i] = l2[i]
                    sideRatio[lo + i] = sr[i]
                }
                lock.unlock()
            }
        }
        let features = LockedDoubles(count: numWins)
        let workerCount = min(numWins, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let chunk = (numWins + workerCount - 1) / workerCount
        let monoSnap = mono
        DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
            let lo = worker * chunk
            let hi = min(numWins, lo + chunk)
            guard lo < hi else { return }
            let count = hi - lo
            var localErr = [Double](repeating: 0, count: count)
            var localLag1 = [Double](repeating: 0, count: count)
            var localLag2 = [Double](repeating: 0, count: count)
            var localSide = [Double](repeating: 0, count: count)
            var scratch = [Double](repeating: 0, count: win)
            var autoc = [Double](repeating: 0, count: arOrder + 1)

            monoSnap.withUnsafeBufferPointer { mPtr in
                hann.withUnsafeBufferPointer { hPtr in
                    for idx in 0..<count {
                        let w = lo + idx
                        let base = mPtr.baseAddress!.advanced(by: w * win)
                        let slice = UnsafeBufferPointer(start: base, count: win)
                        HardwareAccel.windowAndAutocorrelate(
                            samples: slice, window: hPtr, count: win, maxLag: arOrder,
                            windowedScratch: &scratch, into: &autoc, mode: accelMode
                        )
                        if autoc[0] > 1e-6 {
                            let (_, errs) = LPCSolver.levinsonDurbin(autoc: autoc, maxOrder: arOrder)
                            let e = max(1e-6, (errs.last ?? autoc[0]) / Double(win))
                            localErr[idx] = 0.5 * log2(e)
                            localLag1[idx] = autoc[1] / autoc[0]
                            localLag2[idx] = autoc[2] / autoc[0]
                        }
                        if chCount == 2 {
                            let cL = audio.channels[0]
                            let cR = audio.channels[1]
                            var eSum = 1e-6
                            var eDiff = 1e-6
                            let sLo = w * win
                            let sHi = sLo + win
                            for i in sLo..<sHi {
                                let l = Double(cL[i])
                                let r = Double(cR[i])
                                let m = 0.5 * (l + r)
                                let s = l - r
                                eSum += m * m
                                eDiff += s * s
                            }
                            localSide[idx] = 0.5 * log2(eDiff / eSum)
                        }
                    }
                }
            }
            features.writeSlice(lo, localErr, localLag1, localLag2, localSide)
        }
        let logErr = features.logErr
        let lag1 = features.lag1
        let lag2 = features.lag2
        let sideRatio = features.sideRatio

        // Compute joint spectral + energy + stereo-image divergence between adjacent windows.
        var peaks: [(pos: Int, score: Double)] = []
        for w in 1..<(numWins - 1) {
            let dErr = abs(logErr[w] - logErr[w - 1])
            let dSpec = abs(lag1[w] - lag1[w - 1]) + abs(lag2[w] - lag2[w - 1])
            let dStereo = (chCount == 2) ? abs(sideRatio[w] - sideRatio[w - 1]) : 0.0
            let score = dErr + 2.5 * dSpec + 0.6 * dStereo

            // Local maximum check over immediate neighbors.
            let prevScore: Double
            if w >= 2 {
                prevScore = abs(logErr[w - 1] - logErr[w - 2])
                    + 2.5 * (abs(lag1[w - 1] - lag1[w - 2]) + abs(lag2[w - 1] - lag2[w - 2]))
                    + ((chCount == 2) ? 0.6 * abs(sideRatio[w - 1] - sideRatio[w - 2]) : 0.0)
            } else {
                prevScore = 0.0
            }
            let nextScore = abs(logErr[w + 1] - logErr[w])
                + 2.5 * (abs(lag1[w + 1] - lag1[w]) + abs(lag2[w + 1] - lag2[w]))
                + ((chCount == 2) ? 0.6 * abs(sideRatio[w + 1] - sideRatio[w]) : 0.0)

            if score >= 1.35 && score >= prevScore && score >= nextScore {
                peaks.append((w * win, score))
            }
        }

        peaks.sort { $0.score > $1.score }
        var chosen: [Int] = []
        for p in peaks {
            if chosen.count >= maxCount { break }
            if chosen.allSatisfy({ abs($0 - p.pos) >= 512 }) {
                chosen.append(p.pos)
            }
        }
        return chosen.sorted()
    }

    /// Multi-channel `O(1)` prefix-sum Generalized Likelihood Ratio (GLR) change-point detector.
    /// Precomputes autocorrelation prefix sums on 32-sample micro-blocks across `L, R, M, S` (or mono),
    /// then scores exact multi-scale (`W = 512, 1024, 2048`) split bit-gains
    /// `GLR(t) = B([t-W, t+W)) - B([t-W, t)) - B([t, t+W))` at 32-sample resolution in `O(N)` time.
    /// Catches spectral, transient, and stereo-image switches missed by amplitude-ratio onset detectors.
    public static func detectGLRChangePoints(
        audio: AudioBuffer,
        maxCount: Int,
        minSpacing: Int = 256
    ) -> [Int] {
        let total = audio.frameCount
        let hop = 32
        let pOrd = 10
        let numHops = total / hop
        guard numHops >= 64, maxCount > 0 else { return [] }

        let chCount = audio.channelCount
        let sigCount = (chCount == 2) ? 4 : 1

        // Compute block-level lag sums for each 32-sample hop in parallel (O(N * pOrd), low RAM).
        final class BlockSumsBox: @unchecked Sendable {
            let lock = NSLock()
            var data: [Double] // layout: [sig * (numHops + 1) * (pOrd + 1) + h * (pOrd + 1) + lag]
            init(count: Int) { data = [Double](repeating: 0, count: count) }
            func writeChunk(sig: Int, hLo: Int, hHi: Int, strideLag: Int, strideSig: Int, buf: [Double]) {
                lock.lock()
                let base = sig * strideSig + (hLo + 1) * strideLag
                for i in 0..<buf.count { data[base + i] = buf[i] }
                lock.unlock()
            }
        }

        let strideLag = pOrd + 1
        let strideSig = (numHops + 1) * strideLag
        let box = BlockSumsBox(count: sigCount * strideSig)

        let workerCount = min(numHops, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let chunkHops = (numHops + workerCount - 1) / workerCount

        DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
            let hLo = worker * chunkHops
            let hHi = min(numHops, hLo + chunkHops)
            guard hLo < hHi else { return }
            let countH = hHi - hLo

            let sStart = max(0, hLo * hop - pOrd)
            let sEnd = hHi * hop
            let sLen = sEnd - sStart
            var sigBuf = [[Double]](repeating: [Double](repeating: 0, count: sLen), count: sigCount)

            if chCount == 2 {
                let cL = audio.channels[0]
                let cR = audio.channels[1]
                for i in 0..<sLen {
                    let idx = sStart + i
                    let li = Int64(cL[idx])
                    let ri = Int64(cR[idx])
                    sigBuf[0][i] = Double(li)
                    sigBuf[1][i] = Double(ri)
                    sigBuf[2][i] = Double((li &+ ri) >> 1)
                    sigBuf[3][i] = Double(li &- ri)
                }
            } else if chCount == 1 {
                let c0 = audio.channels[0]
                for i in 0..<sLen { sigBuf[0][i] = Double(c0[sStart + i]) }
            } else {
                let inv = 1.0 / Double(chCount)
                for ch in 0..<chCount {
                    let c = audio.channels[ch]
                    for i in 0..<sLen { sigBuf[0][i] += Double(c[sStart + i]) * inv }
                }
            }

            for sig in 0..<sigCount {
                var out = [Double](repeating: 0, count: countH * strideLag)
                let x = sigBuf[sig]
                for hRel in 0..<countH {
                    let gLo = (hLo + hRel) * hop
                    let gHi = gLo + hop
                    let row = hRel * strideLag
                    for lag in 0...pOrd {
                        let iStart = max(gLo, lag)
                        var sum = 0.0
                        var idx = iStart
                        while idx < gHi {
                            let loc = idx - sStart
                            sum += x[loc] * x[loc - lag]
                            idx += 1
                        }
                        out[row + lag] = sum
                    }
                }
                box.writeChunk(sig: sig, hLo: hLo, hHi: hHi, strideLag: strideLag, strideSig: strideSig, buf: out)
            }
        }

        // Convert hop sums to prefix sums in O(numHops * pOrd * sigCount) (~1 ms!).
        var pref = box.data
        for sig in 0..<sigCount {
            let sigBase = sig * strideSig
            for h in 1...numHops {
                let cur = sigBase + h * strideLag
                let prev = cur - strideLag
                for lag in 0...pOrd {
                    pref[cur + lag] += pref[prev + lag]
                }
            }
        }

        // Score multi-scale GLR split gain at every 32-sample hop in parallel!
        let prefSnap = pref
        final class ScoresBox: @unchecked Sendable {
            let lock = NSLock()
            var scores: [Double]
            init(count: Int) { scores = [Double](repeating: 0, count: count) }
            func writeSlice(_ lo: Int, _ vals: [Double]) {
                lock.lock()
                for i in 0..<vals.count { scores[lo + i] = vals[i] }
                lock.unlock()
            }
        }
        let scoresBox = ScoresBox(count: numHops)
        let evalLo = 16
        let evalHi = numHops - 16
        let evalCount = max(0, evalHi - evalLo)
        guard evalCount > 0 else { return [] }
        let sWorkers = min(evalCount, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let sChunk = (evalCount + sWorkers - 1) / sWorkers

        DispatchQueue.concurrentPerform(iterations: sWorkers) { worker in
            let wLo = evalLo + worker * sChunk
            let wHi = min(evalHi, wLo + sChunk)
            guard wLo < wHi else { return }
            var local = [Double](repeating: 0, count: wHi - wLo)
            var autoc = [Double](repeating: 0, count: pOrd + 1)

            @inline(__always)
            func sampleVal(sig: Int, index: Int) -> Double {
                if chCount == 2 {
                    let li = Int64(audio.channels[0][index])
                    let ri = Int64(audio.channels[1][index])
                    switch sig {
                    case 0: return Double(li)
                    case 1: return Double(ri)
                    case 2: return Double((li &+ ri) >> 1)
                    default: return Double(li &- ri)
                    }
                } else if chCount == 1 {
                    return Double(audio.channels[0][index])
                } else {
                    var acc = 0.0
                    for ch in 0..<chCount { acc += Double(audio.channels[ch][index]) }
                    return acc / Double(chCount)
                }
            }

            @inline(__always)
            func arBits(sig: Int, hS: Int, hE: Int) -> Double {
                let sIdx = hS * hop
                let len = (hE - hS) * hop
                guard len > pOrd + 4 else { return 0.0 }
                let sBase = sig * strideSig + hS * strideLag
                let eBase = sig * strideSig + hE * strideLag
                autoc[0] = prefSnap[eBase] - prefSnap[sBase]
                guard autoc[0] > 1e-6 else { return 0.0 }
                // Subtract the `lag` cross-boundary products `[sIdx ..< sIdx + lag)` so `autoc[0...pOrd]`
                // is the EXACT biased autocorrelation of `x[sIdx ..< eIdx]` (guaranteed PSD Toeplitz!).
                var border = [Double](repeating: 0, count: 2 * pOrd)
                let bLo = max(0, sIdx - pOrd)
                let bHi = min(total, sIdx + pOrd)
                for k in bLo..<bHi {
                    border[k - (sIdx - pOrd)] = sampleVal(sig: sig, index: k)
                }
                for lag in 1...pOrd {
                    var leak = 0.0
                    let startI = max(sIdx, lag)
                    let endI = sIdx + lag
                    if startI < endI {
                        var i = startI
                        while i < endI {
                            let off = i - (sIdx - pOrd)
                            leak += border[off] * border[off - lag]
                            i += 1
                        }
                    }
                    autoc[lag] = (prefSnap[eBase + lag] - prefSnap[sBase + lag]) - leak
                }
                // Tiny diagonal loading keeps Levinson-Durbin well-conditioned on pure noiseless sinusoids.
                autoc[0] *= 1.00001
                // Inline Levinson-Durbin error recurrence (no array allocations!).
                var err = autoc[0]
                var a0 = 0.0, a1 = 0.0, a2 = 0.0, a3 = 0.0, a4 = 0.0
                var a5 = 0.0, a6 = 0.0, a7 = 0.0, a8 = 0.0, a9 = 0.0
                var p0 = 0.0, p1 = 0.0, p2 = 0.0, p3 = 0.0, p4 = 0.0
                var p5 = 0.0, p6 = 0.0, p7 = 0.0, p8 = 0.0, p9 = 0.0
                for ord in 1...pOrd {
                    var sum = autoc[ord]
                    if ord > 1 { sum -= p0 * autoc[ord - 1] }
                    if ord > 2 { sum -= p1 * autoc[ord - 2] }
                    if ord > 3 { sum -= p2 * autoc[ord - 3] }
                    if ord > 4 { sum -= p3 * autoc[ord - 4] }
                    if ord > 5 { sum -= p4 * autoc[ord - 5] }
                    if ord > 6 { sum -= p5 * autoc[ord - 6] }
                    if ord > 7 { sum -= p6 * autoc[ord - 7] }
                    if ord > 8 { sum -= p7 * autoc[ord - 8] }
                    if ord > 9 { sum -= p8 * autoc[ord - 9] }
                    let r = sum / err
                    if !r.isFinite || abs(r) >= 0.999999 { break }
                    let k = ord - 1
                    // Update a[0..<ord]
                    switch k {
                    case 0: a0 = r
                    case 1: a0 = p0 - r * p0; a1 = r
                    case 2: a0 = p0 - r * p1; a1 = p1 - r * p0; a2 = r
                    case 3: a0 = p0 - r * p2; a1 = p1 - r * p1; a2 = p2 - r * p0; a3 = r
                    case 4: a0 = p0 - r * p3; a1 = p1 - r * p2; a2 = p2 - r * p1; a3 = p3 - r * p0; a4 = r
                    case 5: a0 = p0 - r * p4; a1 = p1 - r * p3; a2 = p2 - r * p2; a3 = p3 - r * p1; a4 = p4 - r * p0; a5 = r
                    case 6: a0 = p0 - r * p5; a1 = p1 - r * p4; a2 = p2 - r * p3; a3 = p3 - r * p2; a4 = p4 - r * p1; a5 = p5 - r * p0; a6 = r
                    case 7: a0 = p0 - r * p6; a1 = p1 - r * p5; a2 = p2 - r * p4; a3 = p3 - r * p3; a4 = p4 - r * p2; a5 = p5 - r * p1; a6 = p6 - r * p0; a7 = r
                    case 8: a0 = p0 - r * p7; a1 = p1 - r * p6; a2 = p2 - r * p5; a3 = p3 - r * p4; a4 = p4 - r * p3; a5 = p5 - r * p2; a6 = p6 - r * p1; a7 = p7 - r * p0; a8 = r
                    default: a0 = p0 - r * p8; a1 = p1 - r * p7; a2 = p2 - r * p6; a3 = p3 - r * p5; a4 = p4 - r * p4; a5 = p5 - r * p3; a6 = p6 - r * p2; a7 = p7 - r * p1; a8 = p8 - r * p0; a9 = r
                    }
                    err *= (1.0 - r * r)
                    if err <= 1e-9 || !err.isFinite { break }
                    p0 = a0; p1 = a1; p2 = a2; p3 = a3; p4 = a4; p5 = a5; p6 = a6; p7 = a7; p8 = a8; p9 = a9
                }
                _ = p9
                let meanErr = max(1e-6, err / Double(len))
                return Double(len) * (0.5 * log2(meanErr) + 0.72134752)
            }

            @inline(__always)
            func jointBits(hS: Int, hE: Int) -> Double {
                if sigCount == 4 {
                    let bL = arBits(sig: 0, hS: hS, hE: hE)
                    let bR = arBits(sig: 1, hS: hS, hE: hE)
                    let bM = arBits(sig: 2, hS: hS, hE: hE)
                    let bS = arBits(sig: 3, hS: hS, hE: hE)
                    return min(min(bL + bR, bL + bS), min(bS + bR, bM + bS))
                }
                return arBits(sig: 0, hS: hS, hE: hE)
            }

            for h in wLo..<wHi {
                var bestGain = 0.0
                for wHops in [16, 32, 64] { // 512, 1024, 2048 samples on each side
                    if h >= wHops && h + wHops <= numHops {
                        let gain = jointBits(hS: h - wHops, hE: h + wHops)
                            - (jointBits(hS: h - wHops, hE: h) + jointBits(hS: h, hE: h + wHops))
                        if gain > bestGain { bestGain = gain }
                    }
                }
                local[h - wLo] = bestGain
            }
            scoresBox.writeSlice(wLo, local)
        }

        let scores = scoresBox.scores
        // Header + QLP break-even for splitting a stereo/mono block is ~300-600 bits; keep peaks above 300/160 bits.
        let minGain = (chCount == 2) ? 300.0 : 160.0
        var peaks: [(pos: Int, gain: Double)] = []
        for h in (evalLo + 1)..<(evalHi - 1) {
            let s = scores[h]
            if s >= minGain && s >= scores[h - 1] && s >= scores[h + 1] {
                peaks.append((h * hop, s))
            }
        }
        peaks.sort { $0.gain > $1.gain }
        var chosen: [Int] = []
        chosen.reserveCapacity(min(maxCount, peaks.count))
        for pk in peaks {
            if chosen.count >= maxCount { break }
            if chosen.allSatisfy({ abs($0 - pk.pos) >= minSpacing }) {
                chosen.append(pk.pos)
            }
        }
        return chosen.sorted()
    }
}

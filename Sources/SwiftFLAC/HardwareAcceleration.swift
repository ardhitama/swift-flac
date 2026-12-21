import Foundation
#if canImport(Accelerate)
import Accelerate
#endif
#if canImport(Metal)
import Metal
#endif

/// Controls which hardware execution backends the encoder may use.
public enum AccelerationMode: String, Sendable, CaseIterable {
    /// Automatically selects Accelerate/AMX + NEON SIMD on Apple Silicon and dispatches large
    /// candidate batches to Metal GPU when above the break-even threshold.
    case auto
    /// Pure Swift CPU path (scalar/SIMD) without Accelerate BLAS or Metal GPU.
    case cpu
    /// Accelerate (vDSP / BLAS / AMX) and SIMD on CPU without Metal GPU dispatch.
    case accelerate
    /// Accelerate + Metal GPU compute with an aggressive GPU dispatch threshold.
    case metal
}

/// Snapshot of runtime hardware acceleration capabilities detected on the host machine.
public struct HardwareCapabilities: Sendable, CustomStringConvertible {
    public let cpuCoreCount: Int
    public let hasAccelerate: Bool
    public let hasMetal: Bool
    public let metalDeviceName: String?
    public let hasUnifiedMemory: Bool
    public let hasCoreML: Bool

    public static let current: HardwareCapabilities = {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        #if canImport(Accelerate)
        let accel = true
        #else
        let accel = false
        #endif
        #if canImport(Metal)
        let device = MTLCreateSystemDefaultDevice()
        let metal = device != nil
        let name = device?.name
        let unified = device?.hasUnifiedMemory ?? false
        #else
        let metal = false
        let name: String? = nil
        let unified = false
        #endif
        #if canImport(CoreML)
        let coreML = true
        #else
        let coreML = false
        #endif
        return HardwareCapabilities(
            cpuCoreCount: cores,
            hasAccelerate: accel,
            hasMetal: metal,
            metalDeviceName: name,
            hasUnifiedMemory: unified,
            hasCoreML: coreML
        )
    }()

    public var description: String {
        var parts = ["CPU(\(cpuCoreCount) cores)"]
        if hasAccelerate { parts.append("Accelerate/AMX") }
        if hasMetal, let name = metalDeviceName {
            parts.append("Metal(\(name)\(hasUnifiedMemory ? ", unified" : ""))")
        }
        if hasCoreML { parts.append("CoreML") }
        return parts.joined(separator: " + ")
    }
}

/// Packed QLP candidate descriptor for batch residual + Rice bit-cost evaluation (CPU or Metal GPU).
public struct BatchQLPCandidate: Sendable {
    public let qlp: QuantizedLPC
    public let headerBits: Int

    public init(qlp: QuantizedLPC, headerBits: Int) {
        self.qlp = qlp
        self.headerBits = headerBits
    }
}

/// Exact evaluation result for one QLP candidate in a batch.
public struct BatchQLPEvalResult: Sendable, Equatable {
    public let valid: Bool
    /// Exact partitioned Rice/Rice2 residual bit cost (excluding subframe header bits), or `Int.max` if invalid.
    public let residualBits: Int
    /// Total subframe bits (`headerBits + residualBits`), or `Int.max` if invalid.
    public let totalBits: Int
}

/// Thread-safe hardware-accelerated numerical kernels backed by Apple Accelerate (vDSP/BLAS/AMX),
/// NEON SIMD, and Metal GPU compute, with bit-exact pure-Swift fallbacks.
public enum HardwareAccel {
    @inline(__always)
    public static func usesAccelerate(_ mode: AccelerationMode) -> Bool {
        #if canImport(Accelerate)
        return mode != .cpu
        #else
        return false
        #endif
    }

    @inline(__always)
    public static func usesMetal(_ mode: AccelerationMode) -> Bool {
        #if canImport(Metal)
        return (mode == .auto || mode == .metal) && HardwareCapabilities.current.hasMetal
        #else
        return false
        #endif
    }

    /// Applies an apodization window and computes biased autocorrelation lags `0...maxLag`.
    public static func windowAndAutocorrelate(
        samples: UnsafeBufferPointer<Double>,
        window: UnsafeBufferPointer<Double>,
        count n: Int,
        maxLag: Int,
        windowedScratch: inout [Double],
        into autoc: inout [Double],
        mode: AccelerationMode = .auto
    ) {
        if windowedScratch.count < n {
            windowedScratch = [Double](repeating: 0, count: n)
        }
        if autoc.count < maxLag + 1 {
            autoc = [Double](repeating: 0, count: maxLag + 1)
        }
        guard let sBase = samples.baseAddress, let wBase = window.baseAddress, n > 0 else { return }

        #if canImport(Accelerate)
        if usesAccelerate(mode) {
            windowedScratch.withUnsafeMutableBufferPointer { dstPtr in
                let dst = dstPtr.baseAddress!
                vDSP_vmulD(sBase, 1, wBase, 1, dst, 1, vDSP_Length(n))
                for lag in 0...maxLag {
                    let limit = n - lag
                    var dot = 0.0
                    vDSP_dotprD(dst, 1, dst.advanced(by: lag), 1, &dot, vDSP_Length(limit))
                    autoc[lag] = dot
                }
            }
            return
        }
        #endif

        windowedScratch.withUnsafeMutableBufferPointer { dstPtr in
            let dst = dstPtr.baseAddress!
            for i in 0..<n {
                dst[i] = sBase[i] * wBase[i]
            }
        }
        windowedScratch.withUnsafeBufferPointer { wPtr in
            LPCSolver.computeAutocorrelation(wPtr, count: n, maxLag: maxLag, into: &autoc)
        }
    }

    /// Computes unwindowed covariance RHS `b[0..<m]`, first column `A[j, 0]`, and target energy `yEnergy`.
    public static func covarianceBaseDots(
        x: UnsafePointer<Double>,
        count n: Int,
        order m: Int,
        b: inout [Double],
        firstCol: inout [Double],
        mode: AccelerationMode = .auto
    ) -> Double {
        let len = n - m
        guard len > 0 else { return 0.0 }

        #if canImport(Accelerate)
        if usesAccelerate(mode) {
            var yEnergy = 0.0
            let yPtr = x.advanced(by: m)
            vDSP_dotprD(yPtr, 1, yPtr, 1, &yEnergy, vDSP_Length(len))
            let xLag0 = x.advanced(by: m - 1)
            for j in 0..<m {
                let xLagJ = x.advanced(by: m - 1 - j)
                var sumB = 0.0
                var sumA0 = 0.0
                vDSP_dotprD(xLagJ, 1, yPtr, 1, &sumB, vDSP_Length(len))
                vDSP_dotprD(xLagJ, 1, xLag0, 1, &sumA0, vDSP_Length(len))
                b[j] = sumB
                firstCol[j] = sumA0
            }
            return yEnergy
        }
        #endif

        var yEnergy = 0.0
        for i in m..<n {
            let yi = x[i]
            yEnergy += yi * yi
        }
        for j in 0..<m {
            var sumB = 0.0
            var sumA0 = 0.0
            var i = m
            while i < n {
                let xj = x[i - 1 - j]
                sumB += xj * x[i]
                sumA0 += xj * x[i - 1]
                i += 1
            }
            b[j] = sumB
            firstCol[j] = sumA0
        }
        return yEnergy
    }

    /// Computes floating-point prediction residuals `res[i - p] = x[i] - sum_j c[j] * x[i - 1 - j]`
    /// and returns `sum(|res|)`. Uses Accelerate/AMX tiled GEMV when beneficial.
    public static func computeFloatPredictionResiduals(
        x: UnsafePointer<Double>,
        count n: Int,
        coeffs: UnsafePointer<Double>,
        order p: Int,
        residuals: inout [Double],
        absResiduals: inout [Double],
        mode: AccelerationMode = .auto
    ) -> Double {
        let rCount = n - p
        guard rCount > 0 else { return 0.0 }

        #if canImport(Accelerate)
        if usesAccelerate(mode) && rCount >= 128 && p >= 4 {
            // Reversed coefficient vector matches ascending memory order x[i-p ... i-1] for vDSP_convD.
            var revC = [Double](repeating: 0, count: p)
            for j in 0..<p { revC[j] = coeffs[p - 1 - j] }
            residuals.withUnsafeMutableBufferPointer { rPtr in
                let rBase = rPtr.baseAddress!
                // Correlation: pred[k] = sum_{j=0}^{p-1} x[k + j] * revC[j] = sum_{j=0}^{p-1} coeffs[j] * x[k + p - 1 - j].
                vDSP_convD(x, 1, revC, 1, rBase, 1, vDSP_Length(rCount), vDSP_Length(p))
                // residuals = x[p...] - pred  (vDSP_vsubD computes B - A: dst = B - A)
                vDSP_vsubD(rBase, 1, x.advanced(by: p), 1, rBase, 1, vDSP_Length(rCount))
            }
            var absSum = 0.0
            absResiduals.withUnsafeMutableBufferPointer { aPtr in
                residuals.withUnsafeBufferPointer { rPtr in
                    vDSP_vabsD(rPtr.baseAddress!, 1, aPtr.baseAddress!, 1, vDSP_Length(rCount))
                    vDSP_sveD(aPtr.baseAddress!, 1, &absSum, vDSP_Length(rCount))
                }
            }
            return absSum
        }
        #endif

        var absSum = 0.0
        for i in p..<n {
            var pred = 0.0
            var j = 0
            while j < p {
                pred += coeffs[j] * x[i - 1 - j]
                j += 1
            }
            let r = x[i] - pred
            residuals[i - p] = r
            let ar = abs(r)
            absResiduals[i - p] = ar
            absSum += ar
        }
        return absSum
    }

    /// Accumulates weighted normal equations `A = X^T diag(w) X` (lower triangle, row-major `p x p`)
    /// and `b = X^T diag(w) y` using L1-cache-tiled `cblas_dsyrk` / `cblas_dgemv` on Apple AMX.
    public static func accumulateWeightedNormalEquations(
        x: UnsafePointer<Double>,
        count n: Int,
        order p: Int,
        weights: UnsafePointer<Double>,
        matrixA: inout [Double],
        rhsB: inout [Double],
        mode: AccelerationMode = .auto
    ) {
        let rCount = n - p
        guard rCount > 0 else { return }
        for idx in 0..<(p * p) { matrixA[idx] = 0.0 }
        for idx in 0..<p { rhsB[idx] = 0.0 }

        #if canImport(Accelerate)
        if usesAccelerate(mode) && p >= 4 && rCount >= 64 {
            let tileRows = 512
            var zTile = [Double](repeating: 0, count: tileRows * p)
            var wyTile = [Double](repeating: 0, count: tileRows)

            zTile.withUnsafeMutableBufferPointer { zPtr in
                let zBase = zPtr.baseAddress!
                wyTile.withUnsafeMutableBufferPointer { wyPtr in
                    let wyBase = wyPtr.baseAddress!
                    matrixA.withUnsafeMutableBufferPointer { aPtr in
                        let aBase = aPtr.baseAddress!
                        rhsB.withUnsafeMutableBufferPointer { bPtr in
                            let bBase = bPtr.baseAddress!
                            var start = 0
                            while start < rCount {
                                let rows = min(tileRows, rCount - start)
                                for r in 0..<rows {
                                    let rIdx = start + r
                                    let i = rIdx + p
                                    let sw = weights[rIdx].squareRoot()
                                    wyBase[r] = sw * x[i]
                                    let rowPtr = zBase.advanced(by: r * p)
                                    var j = 0
                                    while j < p {
                                        rowPtr[j] = sw * x[i - 1 - j]
                                        j += 1
                                    }
                                }
                                let beta = (start == 0) ? 0.0 : 1.0
                                // A += Z^T * Z (lower triangle, row-major) executed on AMX.
                                cblas_dsyrk(
                                    CblasRowMajor,
                                    CblasLower,
                                    CblasTrans,
                                    Int32(p),
                                    Int32(rows),
                                    1.0,
                                    zBase,
                                    Int32(p),
                                    beta,
                                    aBase,
                                    Int32(p)
                                )
                                // b += Z^T * wy
                                cblas_dgemv(
                                    CblasRowMajor,
                                    CblasTrans,
                                    Int32(rows),
                                    Int32(p),
                                    1.0,
                                    zBase,
                                    Int32(p),
                                    wyBase,
                                    1,
                                    beta,
                                    bBase,
                                    1
                                )
                                start += rows
                            }
                        }
                    }
                }
            }
            return
        }
        #endif

        matrixA.withUnsafeMutableBufferPointer { aPtr in
            let aBase = aPtr.baseAddress!
            rhsB.withUnsafeMutableBufferPointer { bPtr in
                let bBase = bPtr.baseAddress!
                for rIdx in 0..<rCount {
                    let i = rIdx + p
                    let w = weights[rIdx]
                    let wy = w * x[i]
                    var j = 0
                    while j < p {
                        let xj = x[i - 1 - j]
                        let wxj = w * xj
                        bBase[j] += xj * wy
                        let row = j * p
                        var k = 0
                        while k <= j {
                            aBase[row + k] += wxj * x[i - 1 - k]
                            k += 1
                        }
                        j += 1
                    }
                }
            }
        }
    }

    /// Computes gradient `g[j] = sum_{r=0}^{n-p-1} dLoss[r] * (-x[r + p - 1 - j])` using `vDSP_dotprD`.
    public static func computeLagGradient(
        x: UnsafePointer<Double>,
        count n: Int,
        order p: Int,
        dLoss: UnsafePointer<Double>,
        into grad: inout [Double],
        mode: AccelerationMode = .auto
    ) {
        let rCount = n - p
        guard rCount > 0 else { return }
        #if canImport(Accelerate)
        if usesAccelerate(mode) {
            for j in 0..<p {
                var dot = 0.0
                vDSP_dotprD(dLoss, 1, x.advanced(by: p - 1 - j), 1, &dot, vDSP_Length(rCount))
                grad[j] = -dot
            }
            return
        }
        #endif

        for j in 0..<p {
            var dot = 0.0
            let lagBase = p - 1 - j
            for r in 0..<rCount {
                dot += dLoss[r] * x[r + lagBase]
            }
            grad[j] = -dot
        }
    }

    /// Evaluates a batch of candidate quantized LPC predictors on `samples[0..<n]` using Metal GPU
    /// when enabled and above the break-even workload threshold, otherwise on SIMD CPU.
    /// Guaranteed bit-exact with `LPCSolver.computeResiduals` + `RiceCoder.estimateBits`.
    public static func evaluateQLPBatch(
        samples: [Int32],
        candidates: [BatchQLPCandidate],
        maxPartitionOrder: Int,
        allowEscape: Bool,
        mode: AccelerationMode
    ) -> [BatchQLPEvalResult] {
        guard !candidates.isEmpty else { return [] }
        let n = samples.count

        #if canImport(Metal)
        if usesMetal(mode) {
            // Dispatch to Metal GPU when the batch has enough candidates & samples to saturate
            // GPU threadgroups and amortize command submission; `.metal` lowers the threshold.
            let totalWork = candidates.reduce(0) { $0 + max(1, $1.qlp.order) * n }
            let threshold = (mode == .metal) ? 16_384 : 25_000_000
            let minCandidates = (mode == .metal) ? 1 : 48
            if totalWork >= threshold,
               candidates.count >= minCandidates,
               n >= 512,
               let gpuResults = MetalQLPEvaluator.shared?.evaluateBatch(
                   samples: samples,
                   candidates: candidates,
                   maxPartitionOrder: maxPartitionOrder,
                   allowEscape: allowEscape,
                   nonBlocking: mode == .auto
               )
            {
                return gpuResults
            }
        }
        #endif

        var results = [BatchQLPEvalResult]()
        results.reserveCapacity(candidates.count)
        var residualsBuf = [Int32](repeating: 0, count: n)
        samples.withUnsafeBufferPointer { sPtr in
            for cand in candidates {
                let ok = LPCSolver.computeResiduals(samples: sPtr, count: n, qlp: cand.qlp, into: &residualsBuf)
                guard ok else {
                    results.append(BatchQLPEvalResult(valid: false, residualBits: Int.max, totalBits: Int.max))
                    continue
                }
                let resBits = residualsBuf.withUnsafeBufferPointer { rPtr in
                    RiceCoder.estimateBits(
                        residuals: rPtr,
                        blocksize: n,
                        predictorOrder: cand.qlp.order,
                        maxPartitionOrder: maxPartitionOrder,
                        allowEscape: allowEscape
                    )
                }
                results.append(BatchQLPEvalResult(valid: true, residualBits: resBits, totalBits: cand.headerBits + resBits))
            }
        }
        return results
    }
}

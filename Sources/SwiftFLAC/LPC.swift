import Foundation

public struct QuantizedLPC: Sendable, Hashable {
    public let order: Int
    public let precision: Int
    public let shift: Int
    public let coeffs: [Int32]
}

public enum LPCSolver {
    /// Computes biased autocorrelation lags 0...maxLag of `windowed[0..<n]`.
    public static func computeAutocorrelation(
        _ windowed: UnsafeBufferPointer<Double>,
        count n: Int,
        maxLag: Int,
        into autoc: inout [Double]
    ) {
        if autoc.count < maxLag + 1 {
            autoc = [Double](repeating: 0, count: maxLag + 1)
        }
        guard let base = windowed.baseAddress else { return }
        for lag in 0...maxLag {
            var sum0 = 0.0
            var sum1 = 0.0
            var sum2 = 0.0
            var sum3 = 0.0
            let limit = n - lag
            let unrolled = limit & ~3
            var i = 0
            while i < unrolled {
                sum0 += base[i] * base[i + lag]
                sum1 += base[i + 1] * base[i + 1 + lag]
                sum2 += base[i + 2] * base[i + 2 + lag]
                sum3 += base[i + 3] * base[i + 3 + lag]
                i += 4
            }
            var sum = (sum0 + sum1) + (sum2 + sum3)
            while i < limit {
                sum += base[i] * base[i + lag]
                i += 1
            }
            autoc[lag] = sum
        }
    }

    /// Runs Levinson-Durbin recursion on `autoc[0...maxOrder]`.
    /// Returns per-order coefficients (`coeffsByOrder[order - 1]` has length `order`)
    /// and residual error energies (`errors[order - 1]`).
    public static func levinsonDurbin(
        autoc: [Double],
        maxOrder: Int
    ) -> (coeffsByOrder: [[Double]], errors: [Double]) {
        var coeffsByOrder: [[Double]] = []
        coeffsByOrder.reserveCapacity(maxOrder)
        var errors = [Double](repeating: autoc[0], count: maxOrder)

        var err = autoc[0]
        if err <= 0.0 {
            return ([], [])
        }
        var a = [Double](repeating: 0, count: maxOrder)
        var aPrev = [Double](repeating: 0, count: maxOrder)

        for order in 1...maxOrder {
            var sum = autoc[order]
            for j in 0..<(order - 1) {
                sum -= aPrev[j] * autoc[order - 1 - j]
            }
            let r = sum / err
            if !r.isFinite || abs(r) >= 1.0 {
                // Stop recursion if numerical instability hits (nearly singular signal).
                break
            }
            a[order - 1] = r
            for j in 0..<(order - 1) {
                a[j] = aPrev[j] - r * aPrev[order - 2 - j]
            }
            err *= (1.0 - r * r)
            if err <= 0.0 || !err.isFinite {
                coeffsByOrder.append(Array(a[0..<order]))
                errors[order - 1] = 0.0
                break
            }
            coeffsByOrder.append(Array(a[0..<order]))
            errors[order - 1] = err
            for j in 0..<order {
                aPrev[j] = a[j]
            }
        }
        return (coeffsByOrder, errors)
    }

    /// Burg's method (forward + backward prediction error minimization directly on unwindowed signal).
    /// Produces stable reflectors without window tapering distortion (strong on tones & short blocks).
    public static func burg(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        maxOrder: Int
    ) -> (coeffsByOrder: [[Double]], errors: [Double]) {
        let mMax = min(maxOrder, n - 1)
        guard mMax >= 1 else { return ([], []) }

        var f = [Double](repeating: 0, count: n)
        var b = [Double](repeating: 0, count: n)
        var energy = 0.0
        for i in 0..<n {
            let v = Double(samples[i])
            f[i] = v
            b[i] = v
            energy += v * v
        }
        guard energy > 0 else { return ([], []) }

        var coeffsByOrder: [[Double]] = []
        coeffsByOrder.reserveCapacity(mMax)
        var errors: [Double] = []
        errors.reserveCapacity(mMax)

        var a = [Double](repeating: 0, count: mMax)
        var aPrev = [Double](repeating: 0, count: mMax)
        var err = energy / Double(n)

        for order in 1...mMax {
            var num = 0.0
            var den = 0.0
            for i in order..<n {
                let fi = f[i]
                let bi = b[i - 1]
                num += fi * bi
                den += fi * fi + bi * bi
            }
            if den <= 1e-18 { break }
            let k = 2.0 * num / den
            if !k.isFinite || abs(k) >= 0.9999999 {
                // Clamp slightly for pure sinusoids so we still capture the harmonic predictor!
                if !k.isFinite { break }
            }
            let kc = max(-0.9999999, min(0.9999999, k))

            a[order - 1] = kc
            for j in 0..<(order - 1) {
                a[j] = aPrev[j] - kc * aPrev[order - 2 - j]
            }
            err *= (1.0 - kc * kc)
            coeffsByOrder.append(Array(a[0..<order]))
            errors.append(max(0.0, err))

            for j in 0..<order {
                aPrev[j] = a[j]
            }

            // Update forward and backward prediction errors in place (high to low index for `b`).
            var i = n - 1
            while i >= order {
                let fi = f[i]
                let bi = b[i - 1]
                f[i] = fi - kc * bi
                b[i] = bi - kc * fi
                i -= 1
            }
        }
        return (coeffsByOrder, errors)
    }

    /// Solves symmetric positive definite `A * x = b` via Cholesky decomposition with tiny ridge regularization,
    /// returning both the solution `x` and the lower-triangular Cholesky factor `L` (`A + reg*I = L * L^T`).
    public static func solveSPDWithFactor(
        matrix: [Double], // order x order, row-major
        rhs: [Double],
        order p: Int,
        ridge: Double = 1e-12
    ) -> (x: [Double], factor: [Double])? {
        var L = [Double](repeating: 0, count: p * p)
        var trace = 0.0
        for i in 0..<p { trace += matrix[i * p + i] }
        let reg = max(ridge, trace * 1e-13 / Double(max(1, p)))

        for i in 0..<p {
            for j in 0...i {
                var sum = matrix[i * p + j]
                if i == j { sum += reg }
                for k in 0..<j {
                    sum -= L[i * p + k] * L[j * p + k]
                }
                if i == j {
                    if sum <= 0.0 || !sum.isFinite { return nil }
                    L[i * p + j] = sum.squareRoot()
                } else {
                    L[i * p + j] = sum / L[j * p + j]
                }
            }
        }

        // Forward substitution: L * y = rhs
        var y = [Double](repeating: 0, count: p)
        for i in 0..<p {
            var sum = rhs[i]
            for k in 0..<i {
                sum -= L[i * p + k] * y[k]
            }
            y[i] = sum / L[i * p + i]
        }

        // Back substitution: L^T * x = y
        var x = [Double](repeating: 0, count: p)
        for i in stride(from: p - 1, through: 0, by: -1) {
            var sum = y[i]
            for k in (i + 1)..<p {
                sum -= L[k * p + i] * x[k]
            }
            let xi = sum / L[i * p + i]
            if !xi.isFinite { return nil }
            x[i] = xi
        }
        return (x, L)
    }

    /// Solves symmetric positive definite `A * x = b` via Cholesky decomposition with tiny ridge regularization.
    public static func solveSPD(
        matrix: [Double], // order x order, row-major
        rhs: [Double],
        order p: Int,
        ridge: Double = 1e-12
    ) -> [Double]? {
        solveSPDWithFactor(matrix: matrix, rhs: rhs, order: p, ridge: ridge)?.x
    }

    /// Unwindowed covariance / least-squares LPC for ALL orders `1...maxOrder` in a single O(n * maxOrder) pass
    /// using the shift-border Toeplitz recurrence and prefix Cholesky factorization.
    public static func covarianceAllOrders(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        maxOrder: Int
    ) -> (coeffsByOrder: [[Double]], errors: [Double]) {
        let result = covarianceFit(samples: samples, count: n, maxOrder: maxOrder)
        return (result.coeffsByOrder, result.errors)
    }

    /// Retain the lower triangular factor and normal-equation matrix for signal-dependent rounding
    /// and zero-cost Tikhonov/ridge regularization of ill-conditioned high-order tonal filters.
    static func covarianceFit(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        maxOrder: Int,
        accelMode: AccelerationMode = .auto
    ) -> (coeffsByOrder: [[Double]], errors: [Double], factor: [Double], matrixA: [Double], rhsB: [Double]) {
        let m = min(maxOrder, n - 4)
        guard m >= 1, let sBase = samples.baseAddress else { return ([], [], [], [], []) }

        var xd = [Double](repeating: 0, count: n)
        for i in 0..<n { xd[i] = Double(sBase[i]) }

        var A = [Double](repeating: 0, count: m * m)
        var b = [Double](repeating: 0, count: m)
        var firstCol = [Double](repeating: 0, count: m)
        var yEnergy = 0.0
        let countUsed = Double(n - m)

        xd.withUnsafeBufferPointer { xPtr in
            let x = xPtr.baseAddress!
            yEnergy = HardwareAccel.covarianceBaseDots(
                x: x,
                count: n,
                order: m,
                b: &b,
                firstCol: &firstCol,
                mode: accelMode
            )
            for j in 0..<m {
                A[j * m + 0] = firstCol[j]
            }
            // Fill lower triangle of A in O(m^2) via exact shift-border recurrence.
            for j in 1..<m {
                for k in 1...j {
                    A[j * m + k] = A[(j - 1) * m + (k - 1)]
                        + x[m - 1 - j] * x[m - 1 - k]
                        - x[n - 1 - j] * x[n - 1 - k]
                }
            }
        }
        guard yEnergy > 0.0 else { return ([], [], [], [], []) }

        // Single Cholesky factorization L of full m x m matrix A + tiny ridge.
        var L = [Double](repeating: 0, count: m * m)
        var trace = 0.0
        for i in 0..<m { trace += A[i * m + i] }
        let reg = max(1e-12, trace * 1e-13 / Double(m))

        var maxValidOrder = 0
        for i in 0..<m {
            var ok = true
            for j in 0...i {
                var sum = A[i * m + j]
                if i == j { sum += reg }
                for k in 0..<j {
                    sum -= L[i * m + k] * L[j * m + k]
                }
                if i == j {
                    if sum <= 0.0 || !sum.isFinite {
                        ok = false
                        break
                    }
                    L[i * m + j] = sum.squareRoot()
                } else {
                    L[i * m + j] = sum / L[j * m + j]
                }
            }
            if !ok { break }
            maxValidOrder = i + 1
        }
        guard maxValidOrder >= 1 else { return ([], [], [], [], []) }

        // Forward substitution once for all prefix orders 1...maxValidOrder.
        var y = [Double](repeating: 0, count: maxValidOrder)
        for i in 0..<maxValidOrder {
            var sum = b[i]
            for k in 0..<i {
                sum -= L[i * m + k] * y[k]
            }
            y[i] = sum / L[i * m + i]
        }

        // Back-substitute each prefix order p = 1...maxValidOrder.
        var coeffsByOrder: [[Double]] = []
        coeffsByOrder.reserveCapacity(maxValidOrder)
        var errors: [Double] = []
        errors.reserveCapacity(maxValidOrder)
        var explained = 0.0

        for p in 1...maxValidOrder {
            explained += y[p - 1] * y[p - 1]
            let err = max(0.0, (yEnergy - explained) / countUsed)
            var a = [Double](repeating: 0, count: p)
            var finite = true
            for i in stride(from: p - 1, through: 0, by: -1) {
                var sum = y[i]
                for k in (i + 1)..<p {
                    sum -= L[k * m + i] * a[k]
                }
                let val = sum / L[i * m + i]
                if !val.isFinite {
                    finite = false
                    break
                }
                a[i] = val
            }
            if !finite { break }
            coeffsByOrder.append(a)
            errors.append(err)
        }
        return (coeffsByOrder, errors, L, A, b)
    }

    /// Solves Tikhonov/ridge-regularized covariance LPC `(A_p + lambda * meanDiag * I) x = b_p`
    /// directly from the precomputed covariance matrix `A` and RHS `b` in O(p^3) (~20 us).
    /// On ill-conditioned tonal blocks, tiny ridge damping shrinks extreme oscillating taps so
    /// FLAC's QLP shift increases by +1..+2 bits, reducing fixed-point quantization noise.
    static func ridgeCovarianceModels(
        matrixA: [Double],
        rhsB: [Double],
        order p: Int,
        relativeRidges: [Double]
    ) -> [[Double]] {
        let stride = rhsB.count
        guard p >= 4, p <= stride, matrixA.count == stride * stride else { return [] }
        var subA = [Double](repeating: 0, count: p * p)
        var subB = [Double](repeating: 0, count: p)
        var trace = 0.0
        for i in 0..<p {
            subB[i] = rhsB[i]
            trace += matrixA[i * stride + i]
            for j in 0...i {
                subA[i * p + j] = matrixA[i * stride + j]
            }
        }
        guard trace > 0.0 else { return [] }
        let meanDiag = trace / Double(p)
        var out: [[Double]] = []
        out.reserveCapacity(relativeRidges.count)
        for rel in relativeRidges {
            let ridge = max(1e-12, meanDiag * rel)
            if let x = solveSPD(matrix: subA, rhs: subB, order: p, ridge: ridge) {
                if x.reduce(0.0, { max($0, abs($1)) }) <= 200.0 {
                    out.append(x)
                }
            }
        }
        return out
    }

    /// Solves exact box-constrained weighted least squares `min_{a in [lo, hi]^p} 0.5 a^T A a - b^T a`
    /// via cyclic coordinate descent on the precomputed `p x p` SPD normal matrix `A`.
    /// Enables higher FLAC QLP shift (2x-4x finer tap resolution) or tighter precision (-order header bits)
    /// by optimally redistributing tap clipping across all correlated lags in the signal/Fisher metric.
    static func solveBoxQP(
        matrixA: [Double],
        stride: Int,
        rhsB: [Double],
        order p: Int,
        initial: [Double],
        lo: Double,
        hi: Double,
        sweeps: Int = 32
    ) -> [Double] {
        guard p >= 1, stride >= p, matrixA.count >= stride * p, rhsB.count >= p, initial.count >= p else {
            return initial
        }
        var a = [Double](repeating: 0, count: p)
        var diag = [Double](repeating: 0, count: p)
        var trace = 0.0
        for i in 0..<p {
            a[i] = max(lo, min(hi, initial[i]))
            let d = matrixA[i * stride + i]
            diag[i] = d
            trace += d
        }
        guard trace > 0.0 && trace.isFinite else { return a }
        let reg = max(1e-12, trace * 1e-12 / Double(p))
        for i in 0..<p { diag[i] += reg }

        var symA = [Double](repeating: 0, count: p * p)
        for i in 0..<p {
            for j in 0...i {
                let v = matrixA[i * stride + j] + (i == j ? reg : 0.0)
                symA[i * p + j] = v
                symA[j * p + i] = v
            }
        }

        for _ in 0..<sweeps {
            var maxDiff = 0.0
            for i in 0..<p {
                let row = i * p
                var sum = rhsB[i]
                var j = 0
                while j < i {
                    sum -= symA[row + j] * a[j]
                    j += 1
                }
                j = i + 1
                while j < p {
                    sum -= symA[row + j] * a[j]
                    j += 1
                }
                let next = max(lo, min(hi, sum / diag[i]))
                let diff = abs(next - a[i])
                if diff > maxDiff { maxDiff = diff }
                a[i] = next
            }
            if maxDiff < 1e-6 { break }
        }
        return a
    }

    /// Round in the metric of the input samples (or weighted Fisher metric), with an optional
    /// strict signed `maxPrecision` box `[-2^(P-1), 2^(P-1) - 1]` enforced directly inside the
    /// Cholesky beam search so clamped taps are compensated on all remaining lags.
    static func roundWithCovarianceTopK(
        coeffs: [Double],
        shift: Int,
        factor: [Double],
        beamWidth: Int,
        topK: Int = 1,
        maxPrecision: Int = 15
    ) -> [QuantizedLPC] {
        let order = coeffs.count
        let stride = Int(Double(factor.count).squareRoot())
        guard beamWidth > 0, topK > 0, order > 0, stride >= order, factor.count == stride * stride,
              maxPrecision >= 1 && maxPrecision <= 15, shift >= 0 && shift <= 15,
              factor[(order - 1) * (stride + 1)] > 0 else { return [] }
        let qmax = (1 << (maxPrecision - 1)) - 1
        let qmin = -(1 << (maxPrecision - 1))
        let qminD = Double(qmin)
        let qmaxD = Double(qmax)
        let scale = Double(1 << shift)
        var target = [Double](repeating: 0, count: order)
        for i in 0..<order { target[i] = coeffs[i] * scale }

        // Flat double-buffered beam storage avoids ~1,500 per-path [Int32] CoW allocations per call.
        var curTaps = [Int32](repeating: 0, count: beamWidth * order)
        var nextTaps = [Int32](repeating: 0, count: beamWidth * order)
        var curEnergy = [Double](repeating: 0, count: beamWidth)
        var nextEnergy = [Double](repeating: 0, count: beamWidth)
        var pathCount = 1

        let finalKeep = min(max(1, topK), max(1, beamWidth))
        // Maintain top-`keep` lowest-energy candidates in a bounded max-heap (zero full Timsort/_merge).
        var heapSrc = [Int](repeating: 0, count: beamWidth)
        var heapTap = [Int32](repeating: 0, count: beamWidth)
        var heapEng = [Double](repeating: 0, count: beamWidth)

        factor.withUnsafeBufferPointer { fPtr in
            let fBase = fPtr.baseAddress!
            for i in (0..<order).reversed() {
                let diagonal = fBase[i * (stride + 1)]
                guard diagonal > 0.0 && diagonal.isFinite else { pathCount = 0; return }
                let invDiag = 1.0 / diagonal
                let keep = (i == 0) ? finalKeep : beamWidth
                let radius = (i == 0) ? (topK > 1 ? 1 : 0) : (i <= 3 ? 3 : 1)
                var heapSize = 0

                for index in 0..<pathCount {
                    let rowBase = index * order
                    var error = 0.0
                    var j = i + 1
                    while j < order {
                        error += fBase[j * stride + i] * (Double(curTaps[rowBase + j]) - target[j])
                        j += 1
                    }
                    let center = target[i] - error * invDiag
                    guard center.isFinite else { continue }
                    let nearest = Int(max(qminD, min(qmaxD, center.rounded())))
                    let loQ = max(qmin, nearest - radius)
                    let hiQ = min(qmax, nearest + radius)
                    let baseEnergy = curEnergy[index]

                    var q = loQ
                    while q <= hiQ {
                        let delta = (Double(q) - center) * diagonal
                        let energy = baseEnergy + delta * delta
                        if heapSize < keep {
                            // Push onto max-heap (largest energy at root 0).
                            var pos = heapSize
                            heapSize += 1
                            while pos > 0 {
                                let parent = (pos - 1) >> 1
                                if heapEng[parent] >= energy { break }
                                heapEng[pos] = heapEng[parent]
                                heapSrc[pos] = heapSrc[parent]
                                heapTap[pos] = heapTap[parent]
                                pos = parent
                            }
                            heapEng[pos] = energy
                            heapSrc[pos] = index
                            heapTap[pos] = Int32(q)
                        } else if energy < heapEng[0] {
                            // Replace root and sift down.
                            var pos = 0
                            while true {
                                let left = (pos << 1) + 1
                                if left >= keep { break }
                                let right = left + 1
                                let child = (right < keep && heapEng[right] > heapEng[left]) ? right : left
                                if energy >= heapEng[child] { break }
                                heapEng[pos] = heapEng[child]
                                heapSrc[pos] = heapSrc[child]
                                heapTap[pos] = heapTap[child]
                                pos = child
                            }
                            heapEng[pos] = energy
                            heapSrc[pos] = index
                            heapTap[pos] = Int32(q)
                        }
                        q += 1
                    }
                }

                guard heapSize > 0 else { pathCount = 0; return }

                // Extract in ascending energy order (heapsort on <= beamWidth items, zero allocations).
                var sortedCount = heapSize
                while sortedCount > 1 {
                    sortedCount -= 1
                    let maxE = heapEng[0], maxS = heapSrc[0], maxT = heapTap[0]
                    let lastE = heapEng[sortedCount], lastS = heapSrc[sortedCount], lastT = heapTap[sortedCount]
                    heapEng[sortedCount] = maxE
                    heapSrc[sortedCount] = maxS
                    heapTap[sortedCount] = maxT
                    var pos = 0
                    while true {
                        let left = (pos << 1) + 1
                        if left >= sortedCount { break }
                        let right = left + 1
                        let child = (right < sortedCount && heapEng[right] > heapEng[left]) ? right : left
                        if lastE >= heapEng[child] { break }
                        heapEng[pos] = heapEng[child]
                        heapSrc[pos] = heapSrc[child]
                        heapTap[pos] = heapTap[child]
                        pos = child
                    }
                    heapEng[pos] = lastE
                    heapSrc[pos] = lastS
                    heapTap[pos] = lastT
                }

                for k in 0..<heapSize {
                    let srcBase = heapSrc[k] * order
                    let dstBase = k * order
                    var t = i + 1
                    while t < order {
                        nextTaps[dstBase + t] = curTaps[srcBase + t]
                        t += 1
                    }
                    nextTaps[dstBase + i] = heapTap[k]
                    nextEnergy[k] = heapEng[k]
                }
                swap(&curTaps, &nextTaps)
                swap(&curEnergy, &nextEnergy)
                pathCount = heapSize
            }
        }

        guard pathCount > 0 else { return [] }
        var results: [QuantizedLPC] = []
        results.reserveCapacity(pathCount)
        var seen = Set<QuantizedLPC>()
        for k in 0..<pathCount {
            let base = k * order
            let taps = Array(curTaps[base..<(base + order)])
            let q = compactQuantized(QuantizedLPC(order: order, precision: maxPrecision, shift: shift, coeffs: taps))
            if !q.coeffs.allSatisfy({ $0 == 0 }) && seen.insert(q).inserted {
                results.append(q)
            }
        }
        return results
    }

    static func roundWithCovariance(
        coeffs: [Double], shift: Int, factor: [Double], beamWidth: Int
    ) -> QuantizedLPC? {
        roundWithCovarianceTopK(coeffs: coeffs, shift: shift, factor: factor, beamWidth: beamWidth, topK: 1).first
    }

    /// Unwindowed covariance / least-squares LPC directly minimizing sum_{i=order..<n} r_i^2.
    public static func covariance(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        order p: Int
    ) -> [Double]? {
        guard p >= 1 && n > p + 2 else { return nil }
        var A = [Double](repeating: 0, count: p * p)
        var b = [Double](repeating: 0, count: p)
        for i in p..<n {
            let yi = Double(samples[i])
            for j in 0..<p {
                let xj = Double(samples[i - 1 - j])
                b[j] += xj * yi
                for k in 0...j {
                    A[j * p + k] += xj * Double(samples[i - 1 - k])
                }
            }
        }
        return solveSPD(matrix: A, rhs: b, order: p)
    }

    /// Iteratively Reweighted Least Squares (IRLS) approximating minimum partitioned-Rice bitrate:
    /// combines global L1, exact FLAC partition-scale-normalized L1 (`1 / (2^k_m * sqrt(r^2 + eps^2))`
    /// refreshed from live `RiceCoder.optimize` partitions), and geometric-mean fine-partition weights.
    /// Uses Accelerate/AMX tiled `cblas_dsyrk` when enabled and returns the converged weighted normal
    /// equations `(matrixA, rhsB)` and Cholesky factor `weightedFactor` for Box-QP & Fisher-metric quantization.
    public static func irlsWithFactor(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        initialCoeffs: [Double],
        iterations: Int = 5,
        partitionOrder: Int? = nil,
        maxPartitionOrder: Int = 10,
        allowEscape: Bool = true,
        accelMode: AccelerationMode = .auto
    ) -> (models: [[Double]], weightedFactor: [Double]?, matrixA: [Double], rhsB: [Double]) {
        let p = initialCoeffs.count
        guard p >= 1 && n > p + 4, let sBase = samples.baseAddress else { return ([], nil, [], []) }

        var coeffs = initialCoeffs
        var results: [[Double]] = []
        results.reserveCapacity(iterations + 1)
        var lastFactor: [Double]? = nil
        var lastA: [Double] = []
        var lastB: [Double] = []

        var xd = [Double](repeating: 0, count: n)
        for i in 0..<n { xd[i] = Double(sBase[i]) }

        let rCount = n - p
        var signedRes = [Double](repeating: 0, count: rCount)
        var res = [Double](repeating: 0, count: rCount)
        var intRes = [Int32](repeating: 0, count: rCount)
        var weights = [Double](repeating: 0, count: rCount)
        var A = [Double](repeating: 0, count: p * p)
        var b = [Double](repeating: 0, count: p)

        // Fine geometric-mean segment layout (power-of-2 aligned to FLAC partition grid when possible).
        let useFlacPartitions: Bool
        let partWidth: Int
        let segSize: Int
        let segCount: Int
        if let pOrd = partitionOrder, pOrd > 0, (n & ((1 << pOrd) - 1)) == 0, (n >> pOrd) > p {
            useFlacPartitions = true
            partWidth = n >> pOrd
            segSize = partWidth
            segCount = 1 << pOrd
        } else {
            useFlacPartitions = false
            partWidth = 0
            segSize = max(64, min(128, rCount / 8))
            segCount = (rCount + segSize - 1) / segSize
        }
        var segScale = [Double](repeating: 1.0, count: segCount)

        for iter in 0..<iterations {
            let absSum = xd.withUnsafeBufferPointer { xPtr in
                coeffs.withUnsafeBufferPointer { cPtr in
                    HardwareAccel.computeFloatPredictionResiduals(
                        x: xPtr.baseAddress!,
                        count: n,
                        coeffs: cPtr.baseAddress!,
                        order: p,
                        residuals: &signedRes,
                        absResiduals: &res,
                        mode: accelMode
                    )
                }
            }
            let meanAbs = absSum / Double(rCount)
            if meanAbs <= 1e-6 { break }

            // Compute exact Rice-EM weights on late iterations (iter >= 3), directly minimizing
            // exact partitioned Rice bit cost sum_m sum_{i in P_m} |r_i| / 2^{k_m}.
            var usedExactRiceEM = false
            if iter >= 3 && rCount >= 64 {
                var validInt = true
                for i in 0..<rCount {
                    let rv = signedRes[i].rounded(.up)
                    if !rv.isFinite || rv <= Double(Int32.min) || rv > Double(Int32.max) {
                        validInt = false
                        break
                    }
                    intRes[i] = Int32(rv)
                }
                if validInt {
                    let enc = intRes.withUnsafeBufferPointer {
                        RiceCoder.optimize(
                            residuals: $0, blocksize: n, predictorOrder: p,
                            maxPartitionOrder: min(maxPartitionOrder, 10), allowEscape: allowEscape
                        )
                    }
                    let emCount = 1 << enc.partitionOrder
                    let emWidth = n >> enc.partitionOrder
                    let escParam = enc.isRice2 ? 31 : 15
                    for m in 0..<emCount {
                        let rp = enc.partitions[m]
                        let lo = max(0, m * emWidth - p)
                        let hi = (m + 1) * emWidth - p
                        if rp.parameter == escParam {
                            var segMax = 1.0
                            for idx in lo..<hi { if res[idx] > segMax { segMax = res[idx] } }
                            let invPeak = 1.0 / segMax
                            for idx in lo..<hi {
                                let u = res[idx] * invPeak
                                weights[idx] = (0.2 + u * u) * invPeak
                            }
                        } else {
                            let step = Double(1 << min(rp.parameter, 24))
                            let eps = max(0.35, step * (iter < 5 ? 0.12 : 0.05))
                            let eps2 = eps * eps
                            let invStep = 1.0 / step
                            for idx in lo..<hi {
                                let r = res[idx]
                                weights[idx] = invStep / (r * r + eps2).squareRoot()
                            }
                        }
                    }
                    usedExactRiceEM = true
                }
            }

            if !usedExactRiceEM {
                // Compute per-segment / per-FLAC-partition local scale for geometric-mean L1.
                if iter >= 1 && segCount >= 2 {
                    if useFlacPartitions {
                        for s in 0..<segCount {
                            let lo = max(0, s * partWidth - p)
                            let hi = (s + 1) * partWidth - p
                            var segSum = 0.0
                            for idx in lo..<hi { segSum += res[idx] }
                            segScale[s] = max(1.0, max(meanAbs * 0.04, segSum / Double(max(1, hi - lo))))
                        }
                    } else {
                        for s in 0..<segCount {
                            let lo = s * segSize
                            let hi = min(rCount, lo + segSize)
                            var segSum = 0.0
                            for idx in lo..<hi { segSum += res[idx] }
                            segScale[s] = max(1.0, max(meanAbs * 0.04, segSum / Double(hi - lo)))
                        }
                    }
                }

                let globalEps = max(0.5, meanAbs * (iter == 0 ? 0.12 : 0.05))
                if iter == 0 {
                    for rIdx in 0..<rCount {
                        weights[rIdx] = 1.0 / (res[rIdx] + globalEps)
                    }
                } else {
                    for rIdx in 0..<rCount {
                        let segIdx = useFlacPartitions ? ((rIdx + p) / partWidth) : (rIdx / segSize)
                        let sig = segScale[min(segCount - 1, segIdx)]
                        weights[rIdx] = 1.0 / (sig * (res[rIdx] + 0.10 * sig + 0.5))
                    }
                }
            }

            xd.withUnsafeBufferPointer { xPtr in
                weights.withUnsafeBufferPointer { wPtr in
                    HardwareAccel.accumulateWeightedNormalEquations(
                        x: xPtr.baseAddress!,
                        count: n,
                        order: p,
                        weights: wPtr.baseAddress!,
                        matrixA: &A,
                        rhsB: &b,
                        mode: accelMode
                    )
                }
            }

            guard let solved = solveSPDWithFactor(matrix: A, rhs: b, order: p) else { break }
            let maxAbs = solved.x.reduce(0.0) { max($0, abs($1)) }
            if maxAbs > 200.0 { break }
            coeffs = solved.x
            lastFactor = solved.factor
            lastA = A
            lastB = b
            results.append(coeffs)
        }

        // Also run one independent Cauchy heavy-tail step as an extra candidate (for outlier/clipped
        // blocks) WITHOUT overwriting the converged Rice-EM Fisher factor!
        if iterations >= 5 && rCount >= 64 && !results.isEmpty {
            let absSum = xd.withUnsafeBufferPointer { xPtr in
                coeffs.withUnsafeBufferPointer { cPtr in
                    HardwareAccel.computeFloatPredictionResiduals(
                        x: xPtr.baseAddress!, count: n, coeffs: cPtr.baseAddress!, order: p,
                        residuals: &signedRes, absResiduals: &res, mode: accelMode
                    )
                }
            }
            let meanAbs = absSum / Double(rCount)
            if meanAbs > 1e-6 {
                let eps = 0.25 * meanAbs + 0.5
                let eps2 = eps * eps
                for rIdx in 0..<rCount {
                    let r = res[rIdx]
                    weights[rIdx] = 1.0 / (r * r + eps2)
                }
                xd.withUnsafeBufferPointer { xPtr in
                    weights.withUnsafeBufferPointer { wPtr in
                        HardwareAccel.accumulateWeightedNormalEquations(
                            x: xPtr.baseAddress!, count: n, order: p, weights: wPtr.baseAddress!,
                            matrixA: &A, rhsB: &b, mode: accelMode
                        )
                    }
                }
                if let cauchySol = solveSPD(matrix: A, rhs: b, order: p),
                   cauchySol.reduce(0.0, { max($0, abs($1)) }) <= 200.0 {
                    results.append(cauchySol)
                }
            }
        }

        return (results, lastFactor, lastA, lastB)
    }

    /// Fine-partition Geometric-Mean IRLS minimizing `sum_m |P_m| * ln((1/|P_m|) * sum_{i in P_m} |r_i|)`
    /// over fixed fine partitions (width 128), directly targeting deep Rice partitioning even when an
    /// L2 seed initially won at partition_order 0..2.
    static func geometricMeanIRLS(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        initialCoeffs: [Double],
        partWidth: Int = 128,
        iterations: Int = 6,
        accelMode: AccelerationMode = .auto
    ) -> (coeffs: [Double], factor: [Double], matrixA: [Double], rhsB: [Double])? {
        let p = initialCoeffs.count
        let rCount = n - p
        guard p >= 2, rCount >= max(64, partWidth * 2), let sBase = samples.baseAddress else { return nil }

        var xd = [Double](repeating: 0, count: n)
        for i in 0..<n { xd[i] = Double(sBase[i]) }
        var coeffs = initialCoeffs
        var signedRes = [Double](repeating: 0, count: rCount)
        var absRes = [Double](repeating: 0, count: rCount)
        var weights = [Double](repeating: 1.0, count: rCount)
        var A = [Double](repeating: 0, count: p * p)
        var b = [Double](repeating: 0, count: p)
        var lastFactor: [Double]? = nil
        var lastA: [Double] = []
        var lastB: [Double] = []

        let pw = max(32, partWidth)
        let pc = max(1, (n + pw - 1) / pw)

        for _ in 0..<iterations {
            let absSum = xd.withUnsafeBufferPointer { xp in
                coeffs.withUnsafeBufferPointer { cp in
                    HardwareAccel.computeFloatPredictionResiduals(
                        x: xp.baseAddress!, count: n, coeffs: cp.baseAddress!, order: p,
                        residuals: &signedRes, absResiduals: &absRes, mode: accelMode
                    )
                }
            }
            if absSum <= 1e-6 { break }
            let globalFloor = max(1.0, (absSum / Double(rCount)) * 0.04)
            for m in 0..<pc {
                let lo = max(0, m * pw - p)
                let hi = min(rCount, (m + 1) * pw - p)
                guard hi > lo else { continue }
                var segSum = 0.0
                for idx in lo..<hi { segSum += absRes[idx] }
                let mu = max(globalFloor, segSum / Double(hi - lo))
                let eps = max(0.5, 0.08 * mu)
                let invMu = 1.0 / mu
                for idx in lo..<hi {
                    weights[idx] = invMu / (absRes[idx] + eps)
                }
            }
            xd.withUnsafeBufferPointer { xp in
                weights.withUnsafeBufferPointer { wp in
                    HardwareAccel.accumulateWeightedNormalEquations(
                        x: xp.baseAddress!, count: n, order: p, weights: wp.baseAddress!,
                        matrixA: &A, rhsB: &b, mode: accelMode
                    )
                }
            }
            guard let sol = solveSPDWithFactor(matrix: A, rhs: b, order: p),
                  sol.x.reduce(0.0, { max($0, abs($1)) }) <= 200.0 else { break }
            coeffs = sol.x
            lastFactor = sol.factor
            lastA = A
            lastB = b
        }
        guard let fac = lastFactor else { return nil }
        return (coeffs, fac, lastA, lastB)
    }

    public static func irls(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        initialCoeffs: [Double],
        iterations: Int = 5
    ) -> [[Double]] {
        irlsWithFactor(samples: samples, count: n, initialCoeffs: initialCoeffs, iterations: iterations).models
    }

    /// Quantizes floating-point LP coefficients into signed `precision`-bit integers and shift in `0...15`.
    public static func quantize(
        coeffs: [Double],
        precision: Int,
        errorFeedback: Bool = true,
        shiftBias: Int = 0
    ) -> QuantizedLPC? {
        let order = coeffs.count
        guard order >= 1 && order <= 32, precision >= 2 && precision <= 15 else { return nil }

        let qmax = (1 << (precision - 1)) - 1
        let qmin = -(1 << (precision - 1))

        var cmax = 0.0
        for c in coeffs {
            guard c.isFinite else { return nil }
            let a = abs(c)
            if a > cmax { cmax = a }
        }
        guard cmax > 0.0 && cmax.isFinite else { return nil }

        // Match libFLAC frexp-based shift calculation: frexp returns fraction in [0.5, 1) and exponent.
        let exp = Int(floor(log2(cmax)))
        var shift = (precision - 1) - exp - 1 + shiftBias
        if shift > 15 { shift = 15 }
        if shift < -16 { return nil }

        if shiftBias > 0 {
            // Only try a higher shift when every scaled coefficient still fits without clipping.
            let checkShift = (precision - 1) - exp - 1 + shiftBias
            if checkShift > 15 { return nil }
            let checkScale = checkShift >= 0 ? Double(1 << checkShift) : (1.0 / Double(1 << (-checkShift)))
            for c in coeffs {
                let sc = (c * checkScale).rounded()
                if sc > Double(qmax) || sc < Double(qmin) {
                    return nil
                }
            }
        }
        var qCoeffs = [Int32](repeating: 0, count: order)
        let scale: Double
        if shift >= 0 {
            scale = Double(1 << shift)
        } else {
            scale = 1.0 / Double(1 << (-shift))
            shift = 0
        }

        if errorFeedback {
            var error = 0.0
            for i in 0..<order {
                error += coeffs[i] * scale
                var q = Int(error.rounded())
                if q > qmax { q = qmax }
                if q < qmin { q = qmin }
                error -= Double(q)
                qCoeffs[i] = Int32(q)
            }
        } else {
            for i in 0..<order {
                var q = Int((coeffs[i] * scale).rounded())
                if q > qmax { q = qmax }
                if q < qmin { q = qmin }
                qCoeffs[i] = Int32(q)
            }
        }

        return QuantizedLPC(order: order, precision: precision, shift: shift, coeffs: qCoeffs)
    }

    @inline(__always)
    private static func load(_ base: UnsafePointer<Int32>, _ i: Int) -> SIMD4<Int32> {
        UnsafeRawPointer(base + i).loadUnaligned(as: SIMD4<Int32>.self)
    }

    @inline(__always)
    private static func loadWide(_ base: UnsafePointer<Int32>, _ i: Int) -> SIMD4<Int64> {
        SIMD4<Int64>(truncatingIfNeeded: load(base, i))
    }

    /// Smallest power of two no less than any magnitude in `samples`.
    @inline(__always)
    private static func peakMagnitude(_ samples: UnsafeBufferPointer<Int32>) -> UInt64 {
        guard let base = samples.baseAddress else { return 1 }
        // `v ^ (v >> 31)` is v for v >= 0 and -v - 1 otherwise.
        var lanes = SIMD4<Int32>.zero
        var i = 0
        while i + 4 <= samples.count {
            let v = load(base, i)
            lanes |= v ^ (v &>> 31)
            i += 4
        }
        var bits = lanes[0] | lanes[1] | lanes[2] | lanes[3]
        while i < samples.count {
            bits |= base[i] ^ (base[i] >> 31)
            i += 1
        }
        return 1 << UInt64(32 - bits.leadingZeroBitCount)
    }

    /// Whether prediction sums and residuals fit in Int32 for every input up to `peak`.
    /// A residual is at most `peak + sum(|c|) * peak` in magnitude.
    @inline(__always)
    private static func fitsNarrow(peak: UInt64, coeffs: [Int32]) -> Bool {
        var gain: UInt64 = 1
        for c in coeffs { gain += UInt64(c.magnitude) }
        return gain * peak <= UInt64(Int32.max)
    }

    /// Residuals in 32-bit arithmetic. Requires `fitsNarrow`.
    private static func narrowResiduals(
        _ sBase: UnsafePointer<Int32>, _ n: Int, _ cBase: UnsafePointer<Int32>, _ order: Int,
        _ shift: Int, _ rBase: UnsafeMutablePointer<Int32>
    ) {
        let shiftVec = SIMD4<Int32>(repeating: Int32(shift))
        var i = order
        while i + 16 <= n {
            var a = SIMD4<Int32>.zero, b = a, c = a, d = a
            for j in 0..<order {
                let q = SIMD4<Int32>(repeating: cBase[j])
                let at = i - 1 - j
                a &+= load(sBase, at) &* q
                b &+= load(sBase, at + 4) &* q
                c &+= load(sBase, at + 8) &* q
                d &+= load(sBase, at + 12) &* q
            }
            let out = UnsafeMutableRawPointer(rBase + (i - order))
            out.storeBytes(of: load(sBase, i) &- (a &>> shiftVec), as: SIMD4<Int32>.self)
            out.storeBytes(of: load(sBase, i + 4) &- (b &>> shiftVec), toByteOffset: 16, as: SIMD4<Int32>.self)
            out.storeBytes(of: load(sBase, i + 8) &- (c &>> shiftVec), toByteOffset: 32, as: SIMD4<Int32>.self)
            out.storeBytes(of: load(sBase, i + 12) &- (d &>> shiftVec), toByteOffset: 48, as: SIMD4<Int32>.self)
            i += 16
        }
        while i < n {
            var sum: Int32 = 0
            for j in 0..<order { sum &+= cBase[j] &* sBase[i - 1 - j] }
            rBase[i - order] = sBase[i] &- (sum >> Int32(shift))
            i += 1
        }
    }

    /// Computes exact FLAC LPC residuals into `residuals[0..<(count - order)]`, in 32-bit lanes when
    /// every prediction sum fits and in 64-bit lanes otherwise.
    /// RFC 9639 §9.2.7.3 excludes Int32.min even though it fits in signed PCM.
    @inline(__always)
    public static func computeResiduals(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        qlp: QuantizedLPC,
        into residuals: inout [Int32]
    ) -> Bool {
        let order = qlp.order
        let rCount = n - order
        if residuals.count < rCount {
            residuals = [Int32](repeating: 0, count: rCount)
        }
        guard rCount > 0, let sBase = samples.baseAddress else { return true }
        let shift = qlp.shift
        let coeffs = qlp.coeffs
        let int32Min = Int64(Int32.min)
        let int32Max = Int64(Int32.max)
        let minVec = SIMD4<Int64>(repeating: int32Min)
        let maxVec = SIMD4<Int64>(repeating: int32Max)
        let shiftVec = SIMD4<Int64>(repeating: Int64(shift))
        let narrow = fitsNarrow(peak: peakMagnitude(samples), coeffs: coeffs)

        return coeffs.withUnsafeBufferPointer { cPtr in
            let cBase = cPtr.baseAddress!
            return residuals.withUnsafeMutableBufferPointer { rPtr in
                let rBase = rPtr.baseAddress!
                if narrow {
                    narrowResiduals(sBase, n, cBase, order, shift, rBase)
                    return true
                }
                var i = order
                while i + 16 <= n {
                    var a = SIMD4<Int64>.zero, b = a, c = a, d = a
                    for j in 0..<order {
                        let q = SIMD4<Int64>(repeating: Int64(cBase[j]))
                        let at = i - 1 - j
                        a &+= loadWide(sBase, at) &* q
                        b &+= loadWide(sBase, at + 4) &* q
                        c &+= loadWide(sBase, at + 8) &* q
                        d &+= loadWide(sBase, at + 12) &* q
                    }
                    a = loadWide(sBase, i) &- (a &>> shiftVec)
                    b = loadWide(sBase, i + 4) &- (b &>> shiftVec)
                    c = loadWide(sBase, i + 8) &- (c &>> shiftVec)
                    d = loadWide(sBase, i + 12) &- (d &>> shiftVec)
                    let low = pointwiseMin(pointwiseMin(a, b), pointwiseMin(c, d))
                    let high = pointwiseMax(pointwiseMax(a, b), pointwiseMax(c, d))
                    if any(low .<= minVec) || any(high .> maxVec) {
                        return false
                    }
                    let out = UnsafeMutableRawPointer(rBase + (i - order))
                    out.storeBytes(of: SIMD4<Int32>(truncatingIfNeeded: a), as: SIMD4<Int32>.self)
                    out.storeBytes(of: SIMD4<Int32>(truncatingIfNeeded: b), toByteOffset: 16, as: SIMD4<Int32>.self)
                    out.storeBytes(of: SIMD4<Int32>(truncatingIfNeeded: c), toByteOffset: 32, as: SIMD4<Int32>.self)
                    out.storeBytes(of: SIMD4<Int32>(truncatingIfNeeded: d), toByteOffset: 48, as: SIMD4<Int32>.self)
                    i += 16
                }
                while i < n {
                    var sum: Int64 = 0
                    var j = 0
                    while j < order {
                        sum &+= Int64(cBase[j]) &* Int64(sBase[i - 1 - j])
                        j += 1
                    }
                    let pred = sum >> shift
                    let r = Int64(sBase[i]) - pred
                    if r <= int32Min || r > int32Max {
                        return false
                    }
                    rBase[i - order] = Int32(r)
                    i += 1
                }
                return true
            }
        }
    }

    /// Computes exact FLAC LPC residuals when input samples are `Int64` (needed for 32-bit stereo side channel).
    @inline(__always)
    public static func computeResidualsWide(
        samples: UnsafeBufferPointer<Int64>,
        count n: Int,
        qlp: QuantizedLPC,
        into residuals: inout [Int32]
    ) -> Bool {
        let order = qlp.order
        let rCount = n - order
        if residuals.count < rCount {
            residuals = [Int32](repeating: 0, count: rCount)
        }
        let shift = qlp.shift
        let coeffs = qlp.coeffs
        let int32Min = Int64(Int32.min)
        let int32Max = Int64(Int32.max)

        return coeffs.withUnsafeBufferPointer { cPtr in
            residuals.withUnsafeMutableBufferPointer { rPtr in
                var i = order
                while i < n {
                    var sum: Int64 = 0
                    var j = 0
                    while j < order {
                        sum &+= Int64(cPtr[j]) &* samples[i - 1 - j]
                        j += 1
                    }
                    let pred = sum >> shift
                    let r = samples[i] - pred
                    if r <= int32Min || r > int32Max {
                        return false
                    }
                    rPtr[i - order] = Int32(r)
                    i += 1
                }
                return true
            }
        }
    }

    /// Losslessly compacts quantized QLP coefficients without changing a single residual:
    /// 1) divides out shared powers of 2 when `shift > 0`,
    /// 2) shrinks `precision` (down to 1) whenever all coefficients fit in fewer signed bits.
    /// Note: dividing out 2 with arithmetic right shift preserves `(sum >> shift)` identically
    /// because `(2*sum') >> shift == sum' >> (shift - 1)`.
    public static func compactQuantized(_ qlp: QuantizedLPC) -> QuantizedLPC {
        var coeffs = qlp.coeffs
        var shift = qlp.shift
        var precision = qlp.precision

        // Factor out common powers of 2 from all coefficients while shift > 0.
        while shift > 0 && coeffs.allSatisfy({ ($0 & 1) == 0 }) {
            for i in 0..<coeffs.count {
                coeffs[i] >>= 1
            }
            shift -= 1
        }

        // Tighten precision to minimum signed width (>= 1) covering all coefficients.
        while precision > 1 {
            let nextMax = Int32((1 << (precision - 2)) - 1)
            let nextMin = -Int32(1 << (precision - 2))
            if coeffs.allSatisfy({ $0 >= nextMin && $0 <= nextMax }) {
                precision -= 1
            } else {
                break
            }
        }

        return QuantizedLPC(order: qlp.order, precision: precision, shift: shift, coeffs: coeffs)
    }

    @inline(__always)
    private static func minCoeffPrecision(_ coeffs: [Int32], shift: Int) -> Int {
        var commonEvenShift = shift
        var mask: Int32 = 0
        for c in coeffs { mask |= c }
        var extraDiv = 0
        while commonEvenShift > 0 && (mask & 1) == 0 {
            mask >>= 1
            commonEvenShift -= 1
            extraDiv += 1
        }
        var maxNeed = 1
        for c in coeffs {
            let v = extraDiv > 0 ? (c >> extraDiv) : c
            let mag: UInt32 = (v >= 0) ? UInt32(v) : UInt32(bitPattern: ~v)
            let bits = (mag == 0) ? 1 : (33 - mag.leadingZeroBitCount)
            if bits > maxNeed { maxNeed = bits }
        }
        return min(15, max(1, maxNeed))
    }

    /// Greedy multi-step + pairwise (opposite- & same-sign) + 2nd-difference triple integer
    /// coordinate-descent refinement jointly minimizing exact QLP header + Rice residual bits in O(n) per move.
    public static func refineQuantized(
        samples: UnsafeBufferPointer<Int32>,
        count n: Int,
        initial: QuantizedLPC,
        maxPartitionOrder: Int,
        allowEscape: Bool,
        maxPasses: Int = 2,
        enablePairwise: Bool = true,
        initialCost: Int,
        correlatedGaps: [Int] = []
    ) -> (qlp: QuantizedLPC, cost: Int) {
        let order = initial.order
        let rCount = n - order
        guard rCount > 0, let sBase = samples.baseAddress else {
            return (compactQuantized(initial), initialCost)
        }

        let fastMaxPOrder = min(maxPartitionOrder, 12)
        let int32Min = Int64(Int32.min)
        let int32Max = Int64(Int32.max)
        let minVec = SIMD4<Int64>(repeating: int32Min)
        let maxVec = SIMD4<Int64>(repeating: int32Max)
        let simdEnd = rCount & ~3

        func runCD(
            seed: QuantizedLPC,
            passes: Int,
            pairwise: Bool,
            triples: Bool
        ) -> (qlp: QuantizedLPC, totalCost: Int) {
            // Allow +1 bit of precision headroom (up to 15) since every move is priced by
            // exact `order * minCoeffPrecision + riceBits`; precision only grows when residual
            // savings strictly exceed the extra `order` header bits.
            let maxAllowPrec = min(15, seed.precision + 1)
            let shift = seed.shift
            let qmax = Int32((1 << (maxAllowPrec - 1)) - 1)
            let qmin = -Int32(1 << (maxAllowPrec - 1))
            var bestCoeffs = seed.coeffs
            var residuals = [Int32](repeating: 0, count: rCount)
            var sums = [Int64](repeating: 0, count: rCount)
            let shiftVec = SIMD4<Int64>(repeating: Int64(shift))

            for k in 0..<rCount {
                let i = k + order
                var sum: Int64 = 0
                for j in 0..<order {
                    sum &+= Int64(bestCoeffs[j]) &* Int64(sBase[i - 1 - j])
                }
                sums[k] = sum
                let r = Int64(sBase[i]) - (sum >> shift)
                if r <= int32Min || r > int32Max {
                    return (compactQuantized(seed), Int.max)
                }
                residuals[k] = Int32(r)
            }

            let initEnc = residuals.withUnsafeBufferPointer {
                RiceCoder.optimize(
                    residuals: $0,
                    blocksize: n,
                    predictorOrder: order,
                    maxPartitionOrder: fastMaxPOrder,
                    allowEscape: allowEscape
                )
            }
            var activePOrder = initEnc.partitionOrder
            var bestTotal = order * minCoeffPrecision(bestCoeffs, shift: shift) + initEnc.totalBits

            // 32-bit copy of `sums`, used while every candidate's sums and residuals fit.
            let peak = peakMagnitude(samples)
            var narrow = fitsNarrow(peak: peak, coeffs: bestCoeffs)
            var narrowSums = narrow ? sums.map { Int32($0) } : []

            /// Fills `residuals` for the coefficients plus up to three deltas in 32-bit arithmetic.
            /// Returns false, leaving the work to the 64-bit path, when they may not fit.
            @inline(__always)
            func narrowEval(_ taps: Int, _ j0: Int, _ d0: Int32, _ j1: Int, _ d1: Int32,
                            _ j2: Int, _ d2: Int32) -> Bool {
                guard narrow else { return false }
                var gain: UInt64 = 1 + UInt64(d0.magnitude) + UInt64(d1.magnitude) + UInt64(d2.magnitude)
                for c in bestCoeffs { gain += UInt64(c.magnitude) }
                guard gain * peak <= UInt64(Int32.max) else { return false }
                let l0 = order - 1 - j0, l1 = order - 1 - j1, l2 = order - 1 - j2
                let v0 = SIMD4<Int32>(repeating: d0), v1 = SIMD4<Int32>(repeating: d1)
                let v2 = SIMD4<Int32>(repeating: d2), sv = SIMD4<Int32>(repeating: Int32(shift))
                narrowSums.withUnsafeBufferPointer { sumPtr in
                    residuals.withUnsafeMutableBufferPointer { rPtr in
                        let sumBase = sumPtr.baseAddress!, rBase = rPtr.baseAddress!
                        var k = 0
                        while k < simdEnd {
                            var sum = load(sumBase, k) &+ load(sBase, k + l0) &* v0
                            if taps > 1 { sum &+= load(sBase, k + l1) &* v1 }
                            if taps > 2 { sum &+= load(sBase, k + l2) &* v2 }
                            UnsafeMutableRawPointer(rBase + k).storeBytes(
                                of: load(sBase, k + order) &- (sum &>> sv), as: SIMD4<Int32>.self)
                            k += 4
                        }
                        while k < rCount {
                            var sum = sumBase[k] &+ sBase[k + l0] &* d0
                            if taps > 1 { sum &+= sBase[k + l1] &* d1 }
                            if taps > 2 { sum &+= sBase[k + l2] &* d2 }
                            rBase[k] = sBase[k + order] &- (sum >> Int32(shift))
                            k += 1
                        }
                    }
                }
                return true
            }

            /// Mirrors an accepted change to `sums` and `bestCoeffs`.
            func syncNarrow() {
                guard narrow else { return }
                narrow = fitsNarrow(peak: peak, coeffs: bestCoeffs)
                guard narrow else { return }
                for k in 0..<rCount { narrowSums[k] = Int32(truncatingIfNeeded: sums[k]) }
            }

            func evalSingleDelta(j: Int, delta: Int32) -> Int? {
                let d = Int64(delta)
                let lagBase = order - 1 - j
                var valid = true
                if !narrowEval(1, j, delta, 0, 0, 0, 0) {
                    residuals.withUnsafeMutableBufferPointer { rPtr in
                        let rBase = rPtr.baseAddress!
                        sums.withUnsafeBufferPointer { sumPtr in
                            let sumBase = sumPtr.baseAddress!
                            var k = 0
                            while k < simdEnd {
                                let sv = SIMD4<Int64>(
                                    Int64(sBase[k + lagBase]),
                                    Int64(sBase[k + lagBase + 1]),
                                    Int64(sBase[k + lagBase + 2]),
                                    Int64(sBase[k + lagBase + 3])
                                )
                                let sumV = SIMD4<Int64>(sumBase[k], sumBase[k + 1], sumBase[k + 2], sumBase[k + 3])
                                let newSum = sumV &+ (sv &* d)
                                let cur = SIMD4<Int64>(
                                    Int64(sBase[k + order]),
                                    Int64(sBase[k + order + 1]),
                                    Int64(sBase[k + order + 2]),
                                    Int64(sBase[k + order + 3])
                                )
                                let r = cur &- (newSum &>> shiftVec)
                                if any(r .<= minVec) || any(r .> maxVec) { valid = false; return }
                                rBase[k] = Int32(r[0])
                                rBase[k + 1] = Int32(r[1])
                                rBase[k + 2] = Int32(r[2])
                                rBase[k + 3] = Int32(r[3])
                                k += 4
                            }
                            while k < rCount {
                                let newSum = sumBase[k] &+ d &* Int64(sBase[k + lagBase])
                                let r = Int64(sBase[k + order]) - (newSum >> shift)
                                if r <= int32Min || r > int32Max { valid = false; return }
                                rBase[k] = Int32(r)
                                k += 1
                            }
                        }
                    }
                }
                guard valid else { return nil }
                let orig = bestCoeffs[j]
                bestCoeffs[j] = orig &+ delta
                let hdr = order * minCoeffPrecision(bestCoeffs, shift: shift)
                bestCoeffs[j] = orig
                let rBits = residuals.withUnsafeBufferPointer {
                    RiceCoder.estimateBitsNearOrder(
                        residuals: $0,
                        blocksize: n,
                        predictorOrder: order,
                        centerOrder: activePOrder,
                        maxPartitionOrder: fastMaxPOrder,
                        allowEscape: allowEscape
                    )
                }
                return hdr + rBits
            }

            func evalPairDelta(j1: Int, j2: Int, d1: Int32, d2: Int32) -> Int? {
                let dd1 = Int64(d1)
                let dd2 = Int64(d2)
                let lag1 = order - 1 - j1
                let lag2 = order - 1 - j2
                var valid = true
                if !narrowEval(2, j1, d1, j2, d2, 0, 0) {
                    residuals.withUnsafeMutableBufferPointer { rPtr in
                        let rBase = rPtr.baseAddress!
                        sums.withUnsafeBufferPointer { sumPtr in
                            let sumBase = sumPtr.baseAddress!
                            var k = 0
                            while k < simdEnd {
                                let s1 = SIMD4<Int64>(
                                    Int64(sBase[k + lag1]), Int64(sBase[k + lag1 + 1]),
                                    Int64(sBase[k + lag1 + 2]), Int64(sBase[k + lag1 + 3])
                                )
                                let s2 = SIMD4<Int64>(
                                    Int64(sBase[k + lag2]), Int64(sBase[k + lag2 + 1]),
                                    Int64(sBase[k + lag2 + 2]), Int64(sBase[k + lag2 + 3])
                                )
                                let sumV = SIMD4<Int64>(sumBase[k], sumBase[k + 1], sumBase[k + 2], sumBase[k + 3])
                                let newSum = sumV &+ (s1 &* dd1) &+ (s2 &* dd2)
                                let cur = SIMD4<Int64>(
                                    Int64(sBase[k + order]), Int64(sBase[k + order + 1]),
                                    Int64(sBase[k + order + 2]), Int64(sBase[k + order + 3])
                                )
                                let r = cur &- (newSum &>> shiftVec)
                                if any(r .<= minVec) || any(r .> maxVec) { valid = false; return }
                                rBase[k] = Int32(r[0])
                                rBase[k + 1] = Int32(r[1])
                                rBase[k + 2] = Int32(r[2])
                                rBase[k + 3] = Int32(r[3])
                                k += 4
                            }
                            while k < rCount {
                                let newSum = sumBase[k] &+ dd1 &* Int64(sBase[k + lag1]) &+ dd2 &* Int64(sBase[k + lag2])
                                let r = Int64(sBase[k + order]) - (newSum >> shift)
                                if r <= int32Min || r > int32Max { valid = false; return }
                                rBase[k] = Int32(r)
                                k += 1
                            }
                        }
                    }
                }
                guard valid else { return nil }
                let o1 = bestCoeffs[j1], o2 = bestCoeffs[j2]
                bestCoeffs[j1] = o1 &+ d1
                bestCoeffs[j2] = o2 &+ d2
                let hdr = order * minCoeffPrecision(bestCoeffs, shift: shift)
                bestCoeffs[j1] = o1
                bestCoeffs[j2] = o2
                let rBits = residuals.withUnsafeBufferPointer {
                    RiceCoder.estimateBitsNearOrder(
                        residuals: $0,
                        blocksize: n,
                        predictorOrder: order,
                        centerOrder: activePOrder,
                        maxPartitionOrder: fastMaxPOrder,
                        allowEscape: allowEscape
                    )
                }
                return hdr + rBits
            }

            func evalTripleDelta(j: Int, dir: Int32, nyquistPreserve: Bool = false) -> Int? {
                // Second-difference-preserving `[+1, -2, +1]` (preserves DC & slope) or
                // Nyquist-preserving `[+1, +2, +1]` (preserves omega = pi brickwall null).
                let d = Int64(dir)
                let midMult: Int64 = nyquistPreserve ? 2 : -2
                let lag0 = order - 1 - j
                let lag1 = order - 2 - j
                let lag2 = order - 3 - j
                var valid = true
                if !narrowEval(3, j, dir, j + 1, Int32(midMult) &* dir, j + 2, dir) {
                    residuals.withUnsafeMutableBufferPointer { rPtr in
                        let rBase = rPtr.baseAddress!
                        sums.withUnsafeBufferPointer { sumPtr in
                            let sumBase = sumPtr.baseAddress!
                            var k = 0
                            while k < rCount {
                                let comb = Int64(sBase[k + lag0]) &+ midMult &* Int64(sBase[k + lag1]) &+ Int64(sBase[k + lag2])
                                let newSum = sumBase[k] &+ d &* comb
                                let r = Int64(sBase[k + order]) - (newSum >> shift)
                                if r <= int32Min || r > int32Max { valid = false; return }
                                rBase[k] = Int32(r)
                                k += 1
                            }
                        }
                    }
                }
                guard valid else { return nil }
                let o0 = bestCoeffs[j], o1 = bestCoeffs[j + 1], o2 = bestCoeffs[j + 2]
                bestCoeffs[j] = o0 &+ dir
                bestCoeffs[j + 1] = o1 &+ Int32(midMult) &* dir
                bestCoeffs[j + 2] = o2 &+ dir
                let hdr = order * minCoeffPrecision(bestCoeffs, shift: shift)
                bestCoeffs[j] = o0
                bestCoeffs[j + 1] = o1
                bestCoeffs[j + 2] = o2
                let rBits = residuals.withUnsafeBufferPointer {
                    RiceCoder.estimateBitsNearOrder(
                        residuals: $0,
                        blocksize: n,
                        predictorOrder: order,
                        centerOrder: activePOrder,
                        maxPartitionOrder: fastMaxPOrder,
                        allowEscape: allowEscape
                    )
                }
                return hdr + rBits
            }

            let steps: [Int32] = (passes >= 3) ? [4, 2, 1] : [2, 1]
            for pass in 0..<passes {
                var improved = false
                let activeSteps: [Int32] = (pass == 0) ? steps : [1]

                // 1. Single-tap coordinate descent.
                for step in activeSteps {
                    for j in 0..<order {
                        let orig = bestCoeffs[j]
                        var localBestCost = bestTotal
                        var localBestDelta: Int32 = 0

                        for dir: Int32 in [-step, step] {
                            let candVal = Int64(orig) + Int64(dir)
                            if candVal < Int64(qmin) || candVal > Int64(qmax) { continue }
                            if let cost = evalSingleDelta(j: j, delta: dir), cost < localBestCost {
                                localBestCost = cost
                                localBestDelta = dir
                            }
                        }
                        if localBestDelta != 0 {
                            let d = Int64(localBestDelta)
                            let lagBase = order - 1 - j
                            for k in 0..<rCount {
                                sums[k] &+= d &* Int64(sBase[k + lagBase])
                            }
                            bestCoeffs[j] &+= localBestDelta
                            syncNarrow()
                            bestTotal = localBestCost
                            improved = true
                        }
                    }
                }

                // 2. Pairwise perturbations: DC-preserving opposite-sign, Nyquist-preserving same-sign,
                //    plus top pitch-lag correlated non-adjacent pairs.
                if pairwise && order >= 2 {
                    var gaps: [Int] = [1]
                    if passes >= 3 && pass == 0 && order >= 3 { gaps.append(2) }
                    if pass == 0 && !correlatedGaps.isEmpty {
                        for g in correlatedGaps where g >= 2 && g < order && !gaps.contains(g) {
                            gaps.append(g)
                            if gaps.count >= 4 { break }
                        }
                    }
                    for gap in gaps {
                        for j in 0..<(order - gap) {
                            let j2 = j + gap
                            var localBestCost = bestTotal
                            var bestD1: Int32 = 0
                            var bestD2: Int32 = 0

                            let movePairs: [(Int32, Int32)] = (gap == 1 && passes >= 2)
                                ? [(-1, 1), (1, -1), (1, 1), (-1, -1)]
                                : [(-1, 1), (1, -1)]
                            for (d1, d2) in movePairs {
                                let c1 = Int64(bestCoeffs[j]) + Int64(d1)
                                let c2 = Int64(bestCoeffs[j2]) + Int64(d2)
                                if c1 < Int64(qmin) || c1 > Int64(qmax) || c2 < Int64(qmin) || c2 > Int64(qmax) {
                                    continue
                                }
                                if let cost = evalPairDelta(j1: j, j2: j2, d1: d1, d2: d2), cost < localBestCost {
                                    localBestCost = cost
                                    bestD1 = d1
                                    bestD2 = d2
                                }
                            }
                            if bestD1 != 0 || bestD2 != 0 {
                                let dd1 = Int64(bestD1)
                                let dd2 = Int64(bestD2)
                                let lag1 = order - 1 - j
                                let lag2 = order - 1 - j2
                                for k in 0..<rCount {
                                    sums[k] &+= dd1 &* Int64(sBase[k + lag1]) &+ dd2 &* Int64(sBase[k + lag2])
                                }
                                bestCoeffs[j] &+= bestD1
                                bestCoeffs[j2] &+= bestD2
                                syncNarrow()
                                bestTotal = localBestCost
                                improved = true
                            }
                        }
                    }
                }

                // 3. Second-difference-preserving `[+1, -2, +1]` and Nyquist-preserving `[+1, +2, +1]` triples.
                if triples && order >= 3 && pass <= 1 {
                    let modes: [Bool] = (pass == 0) ? [false, true] : [false]
                    for nyqMode in modes {
                        let midMult: Int64 = nyqMode ? 2 : -2
                        for j in 0..<(order - 2) {
                            var localBestCost = bestTotal
                            var localBestDir: Int32 = 0
                            for dir: Int32 in [-1, 1] {
                                let c0 = Int64(bestCoeffs[j]) + Int64(dir)
                                let c1 = Int64(bestCoeffs[j + 1]) + midMult * Int64(dir)
                                let c2 = Int64(bestCoeffs[j + 2]) + Int64(dir)
                                if c0 < Int64(qmin) || c0 > Int64(qmax)
                                    || c1 < Int64(qmin) || c1 > Int64(qmax)
                                    || c2 < Int64(qmin) || c2 > Int64(qmax) { continue }
                                if let cost = evalTripleDelta(j: j, dir: dir, nyquistPreserve: nyqMode), cost < localBestCost {
                                    localBestCost = cost
                                    localBestDir = dir
                                }
                            }
                            if localBestDir != 0 {
                                let d = Int64(localBestDir)
                                let lag0 = order - 1 - j
                                let lag1 = order - 2 - j
                                let lag2 = order - 3 - j
                                for k in 0..<rCount {
                                    let comb = Int64(sBase[k + lag0]) &+ midMult &* Int64(sBase[k + lag1]) &+ Int64(sBase[k + lag2])
                                    sums[k] &+= d &* comb
                                }
                                bestCoeffs[j] &+= localBestDir
                                bestCoeffs[j + 1] &+= Int32(midMult) &* localBestDir
                                bestCoeffs[j + 2] &+= localBestDir
                                syncNarrow()
                                bestTotal = localBestCost
                                improved = true
                            }
                        }
                    }
                }

                if !improved { break }
                // Re-sync active partition order and exact total cost after improvements in this pass.
                for k in 0..<rCount {
                    residuals[k] = Int32(Int64(sBase[k + order]) - (sums[k] >> shift))
                }
                let syncEnc = residuals.withUnsafeBufferPointer {
                    RiceCoder.optimize(
                        residuals: $0,
                        blocksize: n,
                        predictorOrder: order,
                        maxPartitionOrder: fastMaxPOrder,
                        allowEscape: allowEscape
                    )
                }
                activePOrder = syncEnc.partitionOrder
                bestTotal = order * minCoeffPrecision(bestCoeffs, shift: shift) + syncEnc.totalBits
            }

            let finalQLP = compactQuantized(
                QuantizedLPC(order: order, precision: maxAllowPrec, shift: shift, coeffs: bestCoeffs)
            )
            return (finalQLP, bestTotal)
        }

        var (bestQLP, bestTotal) = runCD(
            seed: initial,
            passes: maxPasses,
            pairwise: enablePairwise,
            triples: (enablePairwise && maxPasses >= 3)
        )

        // Precision-tightening clamp trial: if only 1..3 taps force the current precision bit width,
        // clamping them to `precision - 1` immediately saves `order` header bits.
        if bestQLP.precision >= 3 {
            let tighterPrec = bestQLP.precision - 1
            let tMax = Int32((1 << (tighterPrec - 1)) - 1)
            let tMin = -Int32(1 << (tighterPrec - 1))
            var clamped = bestQLP.coeffs
            var changed = 0
            for j in 0..<order {
                let c = clamped[j]
                if c > tMax {
                    clamped[j] = tMax
                    changed += 1
                } else if c < tMin {
                    clamped[j] = tMin
                    changed += 1
                }
            }
            if changed > 0 && changed <= 3 && !clamped.allSatisfy({ $0 == 0 }) {
                let tightSeed = QuantizedLPC(order: order, precision: tighterPrec, shift: bestQLP.shift, coeffs: clamped)
                let (candQLP, candTotal) = runCD(seed: tightSeed, passes: 1, pairwise: enablePairwise, triples: false)
                if candTotal < bestTotal {
                    bestQLP = candQLP
                    bestTotal = candTotal
                }
            }
        }

        // Half-LSB shift-down trial: halving taps & decrementing shift saves `order` header bits
        // whenever coarser quantization error is masked by natural innovation noise (common on 16-bit audio).
        if bestQLP.shift >= 1 && bestQLP.precision >= 5 {
            let downCoeffs = bestQLP.coeffs.map { ($0 >= 0) ? (($0 + 1) >> 1) : -((-$0 + 1) >> 1) }
            if !downCoeffs.allSatisfy({ $0 == 0 }) {
                let downSeed = compactQuantized(
                    QuantizedLPC(order: order, precision: bestQLP.precision - 1, shift: bestQLP.shift - 1, coeffs: downCoeffs)
                )
                let (candQLP, candTotal) = runCD(seed: downSeed, passes: 1, pairwise: false, triples: false)
                if candTotal < bestTotal {
                    bestQLP = candQLP
                    bestTotal = candTotal
                }
            }
        }

        // Half-LSB shift-up trial: doubling taps and incrementing shift gives finer tap resolution
        // (worthwhile when residual savings exceed `order` header bits).
        if enablePairwise && maxPasses >= 2 && bestQLP.shift < 15 && bestQLP.precision < 15 {
            let upCoeffs = bestQLP.coeffs.map { $0 << 1 }
            let upSeed = QuantizedLPC(order: order, precision: bestQLP.precision + 1, shift: bestQLP.shift + 1, coeffs: upCoeffs)
            let (candQLP, candTotal) = runCD(seed: upSeed, passes: 1, pairwise: true, triples: false)
            if candTotal < bestTotal {
                bestQLP = candQLP
                bestTotal = candTotal
            }
        }

        return (bestQLP, bestTotal)
    }

    /// Coordinate-descent refinement for wide (`Int64`) samples such as 32-bit stereo side channels.
    public static func refineQuantizedWide(
        samples: UnsafeBufferPointer<Int64>,
        count n: Int,
        initial: QuantizedLPC,
        maxPartitionOrder: Int,
        allowEscape: Bool,
        maxPasses: Int = 2
    ) -> QuantizedLPC {
        let order = initial.order
        let rCount = n - order
        guard rCount > 0, let sBase = samples.baseAddress else { return compactQuantized(initial) }
        let prec = initial.precision
        let shift = initial.shift
        let qmax = Int32((1 << (prec - 1)) - 1)
        let qmin = -Int32(1 << (prec - 1))
        let fastMaxPOrder = min(maxPartitionOrder, 12)
        let int32Min = Int64(Int32.min)
        let int32Max = Int64(Int32.max)

        var bestCoeffs = initial.coeffs
        var sums = [Int64](repeating: 0, count: rCount)
        var residuals = [Int32](repeating: 0, count: rCount)
        for k in 0..<rCount {
            let i = k + order
            var sum: Int64 = 0
            for j in 0..<order { sum &+= Int64(bestCoeffs[j]) &* sBase[i - 1 - j] }
            sums[k] = sum
            let r = sBase[i] - (sum >> shift)
            if r <= int32Min || r > int32Max { return compactQuantized(initial) }
            residuals[k] = Int32(r)
        }

        var bestTotal = order * minCoeffPrecision(bestCoeffs, shift: shift) + residuals.withUnsafeBufferPointer {
            RiceCoder.estimateBits(residuals: $0, blocksize: n, predictorOrder: order, maxPartitionOrder: fastMaxPOrder, allowEscape: allowEscape)
        }

        for _ in 0..<maxPasses {
            var improved = false
            for j in 0..<order {
                let orig = bestCoeffs[j]
                let lagBase = order - 1 - j
                var localBest = bestTotal
                var localDelta: Int32 = 0
                for dir: Int32 in [-1, 1] {
                    let c = Int64(orig) + Int64(dir)
                    if c < Int64(qmin) || c > Int64(qmax) { continue }
                    let d = Int64(dir)
                    var valid = true
                    for k in 0..<rCount {
                        let r = sBase[k + order] - ((sums[k] &+ d &* sBase[k + lagBase]) >> shift)
                        if r <= int32Min || r > int32Max { valid = false; break }
                        residuals[k] = Int32(r)
                    }
                    guard valid else { continue }
                    bestCoeffs[j] = orig &+ dir
                    let hdr = order * minCoeffPrecision(bestCoeffs, shift: shift)
                    bestCoeffs[j] = orig
                    let total = hdr + residuals.withUnsafeBufferPointer {
                        RiceCoder.estimateBits(residuals: $0, blocksize: n, predictorOrder: order, maxPartitionOrder: fastMaxPOrder, allowEscape: allowEscape)
                    }
                    if total < localBest {
                        localBest = total
                        localDelta = dir
                    }
                }
                if localDelta != 0 {
                    let d = Int64(localDelta)
                    for k in 0..<rCount { sums[k] &+= d &* sBase[k + lagBase] }
                    bestCoeffs[j] &+= localDelta
                    bestTotal = localBest
                    improved = true
                }
            }
            if !improved { break }
        }
        return compactQuantized(QuantizedLPC(order: order, precision: prec, shift: shift, coeffs: bestCoeffs))
    }

    /// Rough theoretical header + residual bit estimate from Levinson/Burg prediction error `err`.
    /// Matches libFLAC's log-error model so candidate screening ranks orders accurately.
    @inline(__always)
    public static func estimateSubframeBitsFromError(
        error: Double,
        blocksize: Int,
        order: Int,
        subframeBPS: Int,
        precision: Int
    ) -> Double {
        let n = Double(max(1, blocksize - order))
        let headerBits = Double(14 + precision + order * (subframeBPS + precision))
        if error <= 0.0 { return headerBits }
        let bps = 0.5 * log2(max(1e-12, error)) + 1.4426950408889634 * 0.5 // ~ Laplace bits/sample heuristic
        return headerBits + n * max(0.0, bps)
    }
}

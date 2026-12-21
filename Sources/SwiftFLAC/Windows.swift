import Foundation

/// Apodization windows used before autocorrelation LPC estimation.
public enum ApodizationWindow: Equatable, Hashable, Sendable {
    case rectangular
    case bartlett
    case bartlettHann
    case blackman
    case blackmanHarris
    case connes
    case flattop
    case gauss(Double)
    case hamming
    case hann
    case kaiserBessel(Double)
    case nuttall
    case tukey(Double)
    case welch
    case partialTukey(parts: Int, overlap: Double, partIndex: Int)
    case punchoutTukey(parts: Int, overlap: Double, partIndex: Int)
    case subdivideTukey(parts: Int, partIndex: Int)

    /// Curated fast set for screening/DP.
    public static func fastSet() -> [ApodizationWindow] {
        [
            .hann,
            .tukey(0.5),
            .blackmanHarris,
        ]
    }

    /// Diverse window set for balanced compression.
    public static func balancedSet() -> [ApodizationWindow] {
        [
            .rectangular,
            .hann,
            .tukey(0.25),
            .tukey(0.5),
            .blackmanHarris,
            .nuttall,
            .gauss(0.35),
            .gauss(0.5),
            .partialTukey(parts: 2, overlap: 0.1, partIndex: 0),
            .partialTukey(parts: 2, overlap: 0.1, partIndex: 1),
            .punchoutTukey(parts: 3, overlap: 0.2, partIndex: 1),
        ]
    }

    /// Curated high-leverage window set for long-stream ultra compression: captures
    /// edge tapers, transient punchouts, and sub-block stationary windows at ~half the cost of `maxSet`.
    public static func longUltraSet(blocksize: Int) -> [ApodizationWindow] {
        var windows: [ApodizationWindow] = [
            .rectangular,
            .hann,
            .blackmanHarris,
            .nuttall,
            .flattop,
            .kaiserBessel(4.0),
            .kaiserBessel(8.0),
            .tukey(0.1),
            .tukey(0.25),
            .tukey(0.5),
            .gauss(0.25),
            .gauss(0.5),
        ]
        if blocksize >= 256 {
            for idx in 0..<2 {
                windows.append(.partialTukey(parts: 2, overlap: 0.1, partIndex: idx))
                windows.append(.subdivideTukey(parts: 2, partIndex: idx))
            }
        }
        if blocksize >= 512 {
            for idx in 0..<3 {
                windows.append(.punchoutTukey(parts: 3, overlap: 0.2, partIndex: idx))
            }
            for idx in 0..<4 {
                windows.append(.punchoutTukey(parts: 4, overlap: 0.1, partIndex: idx))
            }
        }
        return windows
    }

    /// Broad window set for maximum/ultra compression.
    public static func maxSet(blocksize: Int) -> [ApodizationWindow] {
        var windows: [ApodizationWindow] = [
            .rectangular,
            .hann,
            .hamming,
            .bartlett,
            .bartlettHann,
            .blackman,
            .blackmanHarris,
            .nuttall,
            .flattop,
            .connes,
            .welch,
            .kaiserBessel(4.0),
            .kaiserBessel(8.0),
            .tukey(0.1),
            .tukey(0.25),
            .tukey(0.5),
            .tukey(0.75),
            .gauss(0.15),
            .gauss(0.35),
            .gauss(0.5),
        ]
        // Subdivide / partial / punchout tukey windows isolate stationary portions inside mixed blocks.
        if blocksize >= 256 {
            for idx in 0..<2 {
                windows.append(.partialTukey(parts: 2, overlap: 0.1, partIndex: idx))
                windows.append(.subdivideTukey(parts: 2, partIndex: idx))
            }
        }
        if blocksize >= 384 {
            for idx in 0..<3 {
                windows.append(.partialTukey(parts: 3, overlap: 0.1, partIndex: idx))
                windows.append(.punchoutTukey(parts: 3, overlap: 0.2, partIndex: idx))
                windows.append(.subdivideTukey(parts: 3, partIndex: idx))
            }
        }
        if blocksize >= 512 {
            for idx in 0..<4 {
                windows.append(.subdivideTukey(parts: 4, partIndex: idx))
                windows.append(.punchoutTukey(parts: 4, overlap: 0.1, partIndex: idx))
            }
        }
        return windows
    }

    private struct CacheKey: Hashable {
        let window: ApodizationWindow
        let count: Int
    }

    private final class WindowCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CacheKey: [Double]] = [:]
        private var order: [CacheKey] = []
        private let maxEntries = 2048

        func weights(for window: ApodizationWindow, count: Int) -> [Double] {
            let key = CacheKey(window: window, count: count)
            lock.lock()
            if let hit = entries[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()

            var buf = [Double](repeating: 0, count: count)
            window.fill(&buf, count: count)

            lock.lock()
            if entries[key] == nil {
                if order.count >= maxEntries {
                    let evictCount = maxEntries / 4
                    for i in 0..<evictCount {
                        entries.removeValue(forKey: order[i])
                    }
                    order.removeFirst(evictCount)
                }
                entries[key] = buf
                order.append(key)
            }
            let result = entries[key]!
            lock.unlock()
            return result
        }
    }

    private static let cache = WindowCache()

    /// Returns cached window weights of length `n` (thread-safe, avoids repeated trig calls).
    public func cachedWeights(count n: Int) -> [Double] {
        Self.cache.weights(for: self, count: n)
    }

    /// Fills `out` with window weights of length `n`.
    public func fill(_ out: inout [Double], count n: Int) {
        if out.count < n {
            out = [Double](repeating: 0, count: n)
        }
        guard n > 0 else { return }
        if n == 1 {
            out[0] = 1.0
            return
        }

        let nm1 = Double(n - 1)
        switch self {
        case .rectangular:
            for i in 0..<n { out[i] = 1.0 }

        case .bartlett:
            let half = nm1 * 0.5
            for i in 0..<n {
                out[i] = 1.0 - abs((Double(i) - half) / half)
            }

        case .bartlettHann:
            for i in 0..<n {
                let x = Double(i) / nm1
                out[i] = 0.62 - 0.48 * abs(x - 0.5) - 0.38 * cos(2.0 * .pi * x)
            }

        case .blackman:
            for i in 0..<n {
                let x = 2.0 * .pi * Double(i) / nm1
                out[i] = 0.42 - 0.5 * cos(x) + 0.08 * cos(2.0 * x)
            }

        case .blackmanHarris:
            for i in 0..<n {
                let x = 2.0 * .pi * Double(i) / nm1
                out[i] = 0.35875 - 0.48829 * cos(x) + 0.14128 * cos(2.0 * x) - 0.01168 * cos(3.0 * x)
            }

        case .nuttall:
            for i in 0..<n {
                let x = 2.0 * .pi * Double(i) / nm1
                out[i] = 0.355768 - 0.487396 * cos(x) + 0.144232 * cos(2.0 * x) - 0.012604 * cos(3.0 * x)
            }

        case .flattop:
            for i in 0..<n {
                let x = 2.0 * .pi * Double(i) / nm1
                out[i] = 0.21557895
                    - 0.41663158 * cos(x)
                    + 0.277263158 * cos(2.0 * x)
                    - 0.083578947 * cos(3.0 * x)
                    + 0.006947368 * cos(4.0 * x)
            }

        case .connes:
            let half = nm1 * 0.5
            for i in 0..<n {
                let t = (Double(i) - half) / half
                let v = 1.0 - t * t
                out[i] = v * v
            }

        case .welch:
            let half = nm1 * 0.5
            for i in 0..<n {
                let t = (Double(i) - half) / half
                out[i] = 1.0 - t * t
            }

        case .gauss(let stddev):
            let half = nm1 * 0.5
            let denom = max(1e-9, stddev * half)
            for i in 0..<n {
                let t = (Double(i) - half) / denom
                out[i] = exp(-0.5 * t * t)
            }

        case .hamming:
            for i in 0..<n {
                out[i] = 0.54 - 0.46 * cos(2.0 * .pi * Double(i) / nm1)
            }

        case .hann:
            for i in 0..<n {
                out[i] = 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / nm1))
            }

        case .kaiserBessel(let beta):
            let denom = besselI0(beta)
            let half = nm1 * 0.5
            for i in 0..<n {
                let t = (Double(i) - half) / half
                let arg = max(0.0, 1.0 - t * t)
                out[i] = besselI0(beta * arg.squareRoot()) / denom
            }

        case .tukey(let p):
            let clamped = max(0.0, min(1.0, p))
            fillTukey(&out, start: 0, length: n, p: clamped)

        case .partialTukey(let parts, let overlap, let partIndex):
            for i in 0..<n { out[i] = 0.0 }
            let partLen = n / parts
            let extra = Int(Double(partLen) * overlap)
            let start = max(0, partIndex * partLen - extra / 2)
            let end = min(n, (partIndex + 1) * partLen + extra / 2)
            let len = end - start
            if len > 1 {
                fillTukey(&out, start: start, length: len, p: 0.25)
            }

        case .punchoutTukey(let parts, let overlap, let partIndex):
            for i in 0..<n { out[i] = 1.0 }
            let partLen = n / parts
            let extra = Int(Double(partLen) * overlap)
            let cutStart = max(0, partIndex * partLen - extra / 2)
            let cutEnd = min(n, (partIndex + 1) * partLen + extra / 2)
            let taper = max(1, (cutEnd - cutStart) / 6)
            // Smooth cosine taper down to zero before the cut, zero inside, taper back up after.
            let leftTaperStart = max(0, cutStart - taper)
            if cutStart > leftTaperStart {
                let d = Double(cutStart - leftTaperStart)
                for i in leftTaperStart..<cutStart {
                    out[i] = 0.5 * (1.0 + cos(.pi * Double(i - leftTaperStart) / d))
                }
            }
            for i in cutStart..<cutEnd { out[i] = 0.0 }
            let rightTaperEnd = min(n, cutEnd + taper)
            if rightTaperEnd > cutEnd {
                let d = Double(rightTaperEnd - cutEnd)
                for i in cutEnd..<rightTaperEnd {
                    out[i] = 0.5 * (1.0 - cos(.pi * Double(i - cutEnd) / d))
                }
            }

        case .subdivideTukey(let parts, let partIndex):
            // Matches the spirit of libFLAC's subdivide_tukey: progressively overlapping Tukey sub-windows.
            for i in 0..<n { out[i] = 0.0 }
            let denom = max(1, parts)
            let subLen = max(16, (n * 2) / (denom + 1))
            let step = (parts > 1) ? (n - subLen) / (parts - 1) : 0
            let start = max(0, min(n - subLen, partIndex * step))
            fillTukey(&out, start: start, length: min(subLen, n - start), p: 0.5)
        }
    }

    private func besselI0(_ x: Double) -> Double {
        let ax = abs(x)
        var sum = 1.0
        var term = 1.0
        let halfXSq = 0.25 * ax * ax
        for k in 1...20 {
            term *= halfXSq / Double(k * k)
            sum += term
            if term < sum * 1e-15 { break }
        }
        return sum
    }

    private func fillTukey(_ out: inout [Double], start: Int, length: Int, p: Double) {
        guard length > 0 else { return }
        if p <= 0.0 {
            for i in start..<(start + length) { out[i] = 1.0 }
            return
        }
        let np = Int(p * Double(length) * 0.5)
        if np <= 0 {
            for i in start..<(start + length) { out[i] = 1.0 }
            return
        }
        for i in 0..<length {
            let v: Double
            if i < np {
                v = 0.5 * (1.0 - cos(.pi * Double(i) / Double(np)))
            } else if i >= length - np {
                let j = length - 1 - i
                v = 0.5 * (1.0 - cos(.pi * Double(j) / Double(np)))
            } else {
                v = 1.0
            }
            out[start + i] = v
        }
    }
}

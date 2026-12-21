/// Exact partitioned Rice / Rice2 entropy coding selection and bit emission (RFC 9639 §9.2.7).
public struct RicePartition: Sendable {
    /// Either a Rice parameter (0..<escapeParam) or escapeParam for raw coding.
    public let parameter: Int
    /// Valid when `parameter == escapeParam`: bit width of raw signed residuals (0..31).
    public let rawBits: Int
    /// Exact bit cost of this partition including its parameter header (and raw-bits header if escaped).
    public let bitCost: Int
}

public struct ResidualEncoding: Sendable {
    public let isRice2: Bool
    public let partitionOrder: Int
    public let partitions: [RicePartition]
    /// Total bits including 2-bit method, 4-bit partition order, and all partitions.
    public let totalBits: Int
}

public enum RiceCoder {
    @inline(__always)
    public static func zigzag(_ r: Int32) -> UInt32 {
        if r >= 0 {
            return UInt32(bitPattern: r) << 1
        } else {
            return (UInt32(bitPattern: ~r) << 1) | 1
        }
    }

    /// Minimum two's-complement signed bit width capable of representing `r` (0 for `r == 0`).
    @inline(__always)
    public static func signedRawBits(minVal: Int32, maxVal: Int32) -> Int {
        if minVal == 0 && maxVal == 0 {
            return 0
        }
        // Largest magnitude needed: for negative value v, needs bits for (~v) plus sign bit.
        let posMag: UInt32 = (maxVal >= 0) ? UInt32(maxVal) : 0
        let negMag: UInt32 = (minVal < 0) ? UInt32(bitPattern: ~minVal) : 0
        let m = max(posMag, negMag)
        let magBits = 32 - m.leadingZeroBitCount
        return magBits + 1
    }

    /// Returns the maximum valid partition order for `(blocksize, predictorOrder, maxAllowedOrder)`.
    /// Matches RFC 9639 §9.2.7 and reference flac (`blocksize >> p > predictorOrder`).
    public static func maxValidPartitionOrder(
        blocksize: Int,
        predictorOrder: Int,
        maxAllowedOrder: Int
    ) -> Int {
        guard blocksize >= predictorOrder else { return 0 }
        let cap = min(maxAllowedOrder, 15)
        var maxOrder = 0
        var p = 1
        while p <= cap {
            let parts = 1 << p
            if (blocksize & (parts - 1)) != 0 {
                break
            }
            let partSamples = blocksize >> p
            if partSamples <= predictorOrder {
                break
            }
            maxOrder = p
            p += 1
        }
        return maxOrder
    }

    /// The minimum Rice cost is exact in both modes. Keep exactAllK for source compatibility.
    public static func optimize(
        residuals: UnsafeBufferPointer<Int32>,
        blocksize: Int,
        predictorOrder: Int,
        maxPartitionOrder: Int,
        allowEscape: Bool = true,
        exactAllK: Bool = false
    ) -> ResidualEncoding {
        let best = search(residuals, blocksize, predictorOrder, maxPartitionOrder, allowEscape)
        let count = 1 << best.order
        let width = blocksize >> best.order
        var parts: [RicePartition] = []
        parts.reserveCapacity(count)
        for p in 0..<count {
            let start = max(0, p * width - predictorOrder)
            let end = (p + 1) * width - predictorOrder
            let costs = partition(residuals.baseAddress! + start, end - start, allowEscape)
            parts.append(best.rice2 ? costs.long : costs.short)
        }
        return ResidualEncoding(isRice2: best.rice2, partitionOrder: best.order,
                                partitions: parts, totalBits: best.bits)
    }

    /// Exact cost within the requested partition-order budget, without building a partition array.
    public static func estimateBits(
        residuals: UnsafeBufferPointer<Int32>,
        blocksize: Int,
        predictorOrder: Int,
        maxPartitionOrder: Int,
        allowEscape: Bool = true
    ) -> Int {
        search(residuals, blocksize, predictorOrder, maxPartitionOrder, allowEscape).bits
    }

    /// Exact cost searching only partition orders `0` and `[centerOrder - 1 ... centerOrder + 1]`.
    /// Used inside tight coordinate-descent loops where changing one tap by ±1 rarely shifts the
    /// optimal partition order by more than 1, avoiding 5-8x wasted scans of inactive orders.
    public static func estimateBitsNearOrder(
        residuals: UnsafeBufferPointer<Int32>,
        blocksize: Int,
        predictorOrder: Int,
        centerOrder: Int,
        maxPartitionOrder: Int,
        allowEscape: Bool = true
    ) -> Int {
        precondition(blocksize > predictorOrder && residuals.count >= blocksize - predictorOrder)
        let maxOrder = maxValidPartitionOrder(blocksize: blocksize, predictorOrder: predictorOrder,
                                              maxAllowedOrder: maxPartitionOrder)
        let lo = max(0, min(maxOrder, centerOrder - 1))
        let hi = max(0, min(maxOrder, centerOrder + 1))
        let base = residuals.baseAddress!
        var bestBits = Int.max

        @inline(__always)
        func evalOrder(_ order: Int) {
            let count = 1 << order
            let width = blocksize >> order
            if 6 + count * 4 + (count - 1) * min(5, width) >= bestBits { return }
            var short = 6
            var long = 6
            var start = 0
            for p in 0..<count {
                let end = (p + 1) * width - predictorOrder
                let costs = partition(base + start, end - start, allowEscape)
                short += costs.short.bitCost
                long += costs.long.bitCost
                if short >= bestBits && long >= bestBits { return }
                start = end
            }
            if short < bestBits { bestBits = short }
            if long < bestBits { bestBits = long }
        }

        if lo > 0 { evalOrder(0) }
        for order in lo...hi { evalOrder(order) }
        return bestBits
    }

    private static func search(
        _ residuals: UnsafeBufferPointer<Int32>, _ blocksize: Int, _ predictorOrder: Int,
        _ limit: Int, _ allowEscape: Bool
    ) -> (bits: Int, order: Int, rice2: Bool) {
        precondition(blocksize > predictorOrder && residuals.count >= blocksize - predictorOrder)
        let maxOrder = maxValidPartitionOrder(blocksize: blocksize, predictorOrder: predictorOrder,
                                              maxAllowedOrder: limit)
        var best = (bits: Int.max, order: 0, rice2: false)
        let base = residuals.baseAddress!
        for order in 0...maxOrder {
            let count = 1 << order
            let width = blocksize >> order
            // Even zero residuals cost at least one bit per sample or 5 escape bits.
            if 6 + count * 4 + (count - 1) * min(5, width) >= best.bits { break }
            var short = 6
            var long = 6
            var start = 0
            for p in 0..<count {
                let end = (p + 1) * width - predictorOrder
                let costs = partition(base + start, end - start, allowEscape)
                short += costs.short.bitCost
                long += costs.long.bitCost
                if short >= best.bits && long >= best.bits { break }
                start = end
            }
            if short < best.bits { best = (short, order, false) }
            if long < best.bits { best = (long, order, true) }
        }
        return best
    }

    @inline(__always)
    private static func zigzagSIMD4(_ v: SIMD4<Int32>) -> SIMD4<UInt32> {
        // Arithmetic right shift by 31 yields 0 for v >= 0 and -1 (0xFFFFFFFF) for v < 0.
        // Zigzag: (v << 1) ^ (v >> 31) works identically for all Int32 (including negative values).
        let sign = SIMD4<UInt32>(truncatingIfNeeded: v &>> 31)
        let shifted = SIMD4<UInt32>(truncatingIfNeeded: v) &<< 1
        return shifted ^ sign
    }

    /// For folded values u, increasing k by one saves sum(ceil((u >> k)/2)) - n bits.
    /// This decreases monotonically. Each term differs from u / 2^(k+1) by at most
    /// 1/2, so the minimum occurs within one of floor(log2(mean(u))), clipped
    /// to the legal range. Compute both Rice methods together in two SIMD passes.
    @inline(__always)
    private static func partition(
        _ base: UnsafePointer<Int32>, _ n: Int, _ allowEscape: Bool
    ) -> (short: RicePartition, long: RicePartition) {
        var sum: UInt64 = 0
        var largest: UInt32 = 0
        var i = 0
        let simdEnd = n & ~3
        if simdEnd > 0 {
            var sumVec = SIMD4<UInt64>.zero
            var maxVec = SIMD4<UInt32>.zero
            while i < simdEnd {
                let v = SIMD4<Int32>(base[i], base[i + 1], base[i + 2], base[i + 3])
                let u = zigzagSIMD4(v)
                sumVec &+= SIMD4<UInt64>(truncatingIfNeeded: u)
                maxVec.replace(with: u, where: u .> maxVec)
                i += 4
            }
            sum = sumVec[0] &+ sumVec[1] &+ sumVec[2] &+ sumVec[3]
            largest = max(max(maxVec[0], maxVec[1]), max(maxVec[2], maxVec[3]))
        }
        while i < n {
            let u = zigzag(base[i])
            sum &+= UInt64(u)
            largest = max(largest, u)
            i += 1
        }
        // A signed residual needs exactly as many raw bits as its folded value.
        let width = 32 - largest.leadingZeroBitCount
        let escape = allowEscape && width <= 31 ? 5 + n * width : Int.max
        var k = 0
        var cost = n + Int(sum)
        var cost14 = 0
        if sum > UInt64(n) {
            let mean = sum / UInt64(n)
            let lo = min(30, max(0, 62 - mean.leadingZeroBitCount))
            var a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0
            i = 0
            if simdEnd > 0 {
                var aVec = SIMD4<UInt64>.zero
                var bVec = SIMD4<UInt64>.zero
                var cVec = SIMD4<UInt64>.zero
                let loShift = SIMD4<UInt32>(repeating: UInt32(lo))
                let one = SIMD4<UInt32>(repeating: 1)
                let two = SIMD4<UInt32>(repeating: 2)
                while i < simdEnd {
                    let v = SIMD4<Int32>(base[i], base[i + 1], base[i + 2], base[i + 3])
                    let q = zigzagSIMD4(v) &>> loShift
                    aVec &+= SIMD4<UInt64>(truncatingIfNeeded: q)
                    bVec &+= SIMD4<UInt64>(truncatingIfNeeded: q &>> one)
                    cVec &+= SIMD4<UInt64>(truncatingIfNeeded: q &>> two)
                    i += 4
                }
                a = aVec[0] &+ aVec[1] &+ aVec[2] &+ aVec[3]
                b = bVec[0] &+ bVec[1] &+ bVec[2] &+ bVec[3]
                c = cVec[0] &+ cVec[1] &+ cVec[2] &+ cVec[3]
            }
            while i < n {
                let q = zigzag(base[i]) &>> lo
                a &+= UInt64(q)
                b &+= UInt64(q >> 1)
                c &+= UInt64(q >> 2)
                i += 1
            }
            k = lo
            cost = n * (1 + lo) + Int(a)
            let next = n * (2 + lo) + Int(b)
            if lo < 30 && next < cost { k = lo + 1; cost = next }
            let last = n * (3 + lo) + Int(c)
            if lo < 29 && last < cost { k = lo + 2; cost = last }
            if k > 14 {
                var q14: UInt64 = 0
                i = 0
                if simdEnd > 0 {
                    var q14Vec = SIMD4<UInt64>.zero
                    let s14 = SIMD4<UInt32>(repeating: 14)
                    while i < simdEnd {
                        let v = SIMD4<Int32>(base[i], base[i + 1], base[i + 2], base[i + 3])
                        q14Vec &+= SIMD4<UInt64>(truncatingIfNeeded: zigzagSIMD4(v) &>> s14)
                        i += 4
                    }
                    q14 = q14Vec[0] &+ q14Vec[1] &+ q14Vec[2] &+ q14Vec[3]
                }
                while i < n {
                    q14 &+= UInt64(zigzag(base[i]) >> 14)
                    i += 1
                }
                cost14 = 15 * n + Int(q14)
            }
        }
        let shortCost = k > 14 ? cost14 : cost
        let short = escape < shortCost
            ? RicePartition(parameter: 15, rawBits: width, bitCost: 4 + escape)
            : RicePartition(parameter: min(k, 14), rawBits: 0, bitCost: 4 + shortCost)
        let long = escape < cost
            ? RicePartition(parameter: 31, rawBits: width, bitCost: 5 + escape)
            : RicePartition(parameter: k, rawBits: 0, bitCost: 5 + cost)
        return (short, long)
    }

    /// Ultra-fast single-order-pair Rice bit estimate (order 0 and `min(4, maxOrder)`) for
    /// cross-window model screening on actual unwindowed residuals.
    public static func screenBits(
        residuals: UnsafeBufferPointer<Int32>,
        blocksize: Int,
        predictorOrder: Int,
        maxPartitionOrder: Int,
        allowEscape: Bool = true
    ) -> Int {
        let residualCount = blocksize - predictorOrder
        guard residualCount > 0, let rBase = residuals.baseAddress else { return 6 }
        let maxOrder = maxValidPartitionOrder(
            blocksize: blocksize,
            predictorOrder: predictorOrder,
            maxAllowedOrder: min(maxPartitionOrder, 5)
        )

        var maxU: UInt32 = 0
        for i in 0..<residualCount {
            let u = zigzag(rBase[i])
            if u > maxU { maxU = u }
        }
        let isRice2 = (maxU >= (1 << 15))
        let paramBits = isRice2 ? 5 : 4
        let maxK = isRice2 ? 30 : 14

        let ordersToTry: [Int] = (maxOrder >= 4) ? [0, 3, maxOrder] : (maxOrder >= 2 ? [0, maxOrder] : [0])
        var bestBits = Int.max
        for order in ordersToTry {
            let partitions = 1 << order
            let partSamples = blocksize >> order
            var total = 6 + partitions * paramBits
            var offset = 0
            for p in 0..<partitions {
                let n = (p == 0) ? (partSamples - predictorOrder) : partSamples
                if n == 0 { continue }
                var sum: UInt64 = 0
                let end = offset + n
                var i = offset
                while i < end {
                    sum &+= UInt64(zigzag(rBase[i]))
                    i += 1
                }
                if sum == 0 {
                    total += allowEscape ? min(n, 5) : n
                } else {
                    let mean = max(UInt64(1), sum / UInt64(n))
                    let kEst = min(maxK, max(0, 63 - mean.leadingZeroBitCount))
                    let shift = UInt32(kEst)
                    var qSum: UInt64 = 0
                    i = offset
                    while i < end {
                        qSum &+= UInt64(zigzag(rBase[i]) >> shift)
                        i += 1
                    }
                    total += (qSum >= UInt64(Int.max / 2)) ? (Int.max / 2) : (Int(qSum) + n * (1 + kEst))
                }
                offset = end
            }
            if total < bestBits { bestBits = total }
        }
        return bestBits
    }

    public static func write(
        _ encoding: ResidualEncoding,
        residuals: UnsafeBufferPointer<Int32>,
        blocksize: Int,
        predictorOrder: Int,
        to writer: inout BitWriter
    ) {
        let paramBits = encoding.isRice2 ? 5 : 4
        let escapeParam = encoding.isRice2 ? 31 : 15
        writer.writeBits(encoding.isRice2 ? 1 : 0, count: 2)
        writer.writeBits(UInt64(encoding.partitionOrder), count: 4)

        let partitionsCount = 1 << encoding.partitionOrder
        let partSamples = blocksize >> encoding.partitionOrder
        var offset = 0

        for p in 0..<partitionsCount {
            let n = (p == 0) ? (partSamples - predictorOrder) : partSamples
            let rp = encoding.partitions[p]
            writer.writeBits(UInt64(rp.parameter), count: paramBits)
            if rp.parameter == escapeParam {
                writer.writeBits(UInt64(rp.rawBits), count: 5)
                if rp.rawBits > 0 {
                    let end = offset + n
                    for i in offset..<end {
                        writer.writeSigned(Int64(residuals[i]), bits: rp.rawBits)
                    }
                }
            } else {
                let k = rp.parameter
                let end = offset + n
                for i in offset..<end {
                    writer.writeRiceSigned(residuals[i], parameter: k)
                }
            }
            offset += n
        }
    }
}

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
        return scan(residuals.baseAddress!, blocksize, predictorOrder, lo, hi, allowEscape).bits
    }

    private static func search(
        _ residuals: UnsafeBufferPointer<Int32>, _ blocksize: Int, _ predictorOrder: Int,
        _ limit: Int, _ allowEscape: Bool
    ) -> (bits: Int, order: Int, rice2: Bool) {
        precondition(blocksize > predictorOrder && residuals.count >= blocksize - predictorOrder)
        let maxOrder = maxValidPartitionOrder(blocksize: blocksize, predictorOrder: predictorOrder,
                                              maxAllowedOrder: limit)
        return scan(residuals.baseAddress!, blocksize, predictorOrder, 0, maxOrder, allowEscape)
    }

    /// Cheapest encoding over partition order 0 and orders `lo...hi`; ties go to the lowest order,
    /// then to Rice over Rice2. Reads the residuals twice, whatever the number of orders: once for
    /// the sum and width of each finest partition, once for `sum(u >> k)` at every `k` that any
    /// partition can need. Coarser partitions add up the finer ones.
    private static func scan(
        _ base: UnsafePointer<Int32>, _ blocksize: Int, _ predictorOrder: Int,
        _ lo: Int, _ hi: Int, _ allowEscape: Bool
    ) -> (bits: Int, order: Int, rice2: Bool) {
        withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 1 << hi) { sums in
            withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 1 << hi) { bits in
                var finest = hi
                var count = 1 << finest
                var total: UInt64 = 0
                var start = 0
                for p in 0..<count {
                    let end = (p + 1) * (blocksize >> finest) - predictorOrder
                    let (sum, or) = sumAndBits(base + start, end - start)
                    sums[p] = sum
                    bits[p] = or
                    total &+= sum
                    start = end
                }

                // Rice coding everything with one parameter bounds the answer from above. An order
                // costs at least its parameters plus one bit per sample or 5 escape bits.
                let n = blocksize - predictorOrder
                let k0 = firstParameter(total, n) ?? 0
                let bound = 11 + n * (1 + k0) + Int(total >> UInt64(k0))
                while finest > lo, finest > 0,
                      6 + count * 4 + (count - 1) * min(5, blocksize >> finest) >= bound {
                    count >>= 1
                    finest -= 1
                    halve(sums, bits, count)
                }

                var first = 14
                var last = 0
                for p in 0..<count {
                    let width = p == 0 ? (blocksize >> finest) - predictorOrder : blocksize >> finest
                    guard let k = firstParameter(sums[p], width) else { first = 0; continue }
                    first = min(first, k)
                    last = max(last, k + 2)
                }
                last = min(last, 30)
                let span = max(1, last - first + 1)
                return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count * span) { shifted in
                    start = 0
                    for p in 0..<count {
                        let end = (p + 1) * (blocksize >> finest) - predictorOrder
                        shiftedSums(base + start, end - start, sums[p], first, span,
                                    shifted.baseAddress! + p * span)
                        start = end
                    }

                    var best = (bits: Int.max, order: 0, rice2: false)
                    var order = finest
                    while true {
                        if order == 0 || order >= lo {
                            var short = 6
                            var long = 6
                            for p in 0..<count {
                                let width = p == 0 ? (blocksize >> order) - predictorOrder : blocksize >> order
                                let row = shifted.baseAddress! + p * span - first
                                let costs = partitionCosts(width, sums[p], bits[p], allowEscape) { row[$0] }
                                short += costs.short.bitCost
                                long += costs.long.bitCost
                            }
                            let rice2 = long < short
                            let cost = min(short, long)
                            if cost <= best.bits { best = (cost, order, rice2) }
                        }
                        if order == 0 { return best }
                        order -= 1
                        count >>= 1
                        halve(sums, bits, count)
                        for p in 0..<count {
                            for k in 0..<span {
                                shifted[p * span + k] = shifted[2 * p * span + k] &+ shifted[(2 * p + 1) * span + k]
                            }
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func halve(
        _ sums: UnsafeMutableBufferPointer<UInt64>, _ bits: UnsafeMutableBufferPointer<UInt32>, _ count: Int
    ) {
        for p in 0..<count {
            sums[p] = sums[2 * p] &+ sums[2 * p + 1]
            bits[p] = bits[2 * p] | bits[2 * p + 1]
        }
    }

    /// Lowest of the three Rice parameters that can be optimal, or nil when 0 is optimal.
    ///
    /// For folded values u, increasing k by one saves sum(ceil((u >> k)/2)) - n bits.
    /// This decreases monotonically. Each term differs from u / 2^(k+1) by at most
    /// 1/2, so the minimum occurs within one of floor(log2(mean(u))), clipped
    /// to the legal range.
    @inline(__always)
    private static func firstParameter(_ sum: UInt64, _ n: Int) -> Int? {
        guard sum > UInt64(n) else { return nil }
        return min(30, max(0, 62 - (sum / UInt64(n)).leadingZeroBitCount))
    }

    @inline(__always)
    private static func zigzagSIMD4(_ v: SIMD4<Int32>) -> SIMD4<UInt32> {
        // Arithmetic right shift by 31 yields 0 for v >= 0 and -1 (0xFFFFFFFF) for v < 0.
        // Zigzag: (v << 1) ^ (v >> 31) works identically for all Int32 (including negative values).
        let sign = SIMD4<UInt32>(truncatingIfNeeded: v &>> 31)
        let shifted = SIMD4<UInt32>(truncatingIfNeeded: v) &<< 1
        return shifted ^ sign
    }

    @inline(__always)
    private static func load(_ base: UnsafePointer<Int32>, _ i: Int) -> SIMD4<UInt32> {
        zigzagSIMD4(UnsafeRawPointer(base + i).loadUnaligned(as: SIMD4<Int32>.self))
    }

    /// Sum of the folded values, and their bitwise OR, which is as wide as the largest.
    @inline(__always)
    private static func sumAndBits(_ base: UnsafePointer<Int32>, _ n: Int) -> (sum: UInt64, bits: UInt32) {
        var low = SIMD2<UInt64>.zero
        var high = SIMD2<UInt64>.zero
        var lanes = SIMD4<UInt32>.zero
        var i = 0
        while i + 4 <= n {
            let u = load(base, i)
            low &+= SIMD2<UInt64>(truncatingIfNeeded: u.lowHalf)
            high &+= SIMD2<UInt64>(truncatingIfNeeded: u.highHalf)
            lanes |= u
            i += 4
        }
        var sum = (low &+ high).wrappedSum()
        var bits = lanes[0] | lanes[1] | lanes[2] | lanes[3]
        while i < n {
            let u = zigzag(base[i])
            sum &+= UInt64(u)
            bits |= u
            i += 1
        }
        return (sum, bits)
    }

    /// Stores `sum(u >> k)` for `k` in `first..<(first + count)`. `total` is `sum(u)`.
    @inline(__always)
    private static func shiftedSums(
        _ base: UnsafePointer<Int32>, _ n: Int, _ total: UInt64, _ first: Int, _ count: Int,
        _ out: UnsafeMutablePointer<UInt64>
    ) {
        var j = 0
        while j < count {
            // Four parameters per pass keep every accumulator in a register.
            let k = UInt32(first + j)
            let s0 = SIMD4<UInt32>(repeating: k), s1 = SIMD4<UInt32>(repeating: min(31, k + 1))
            let s2 = SIMD4<UInt32>(repeating: min(31, k + 2)), s3 = SIMD4<UInt32>(repeating: min(31, k + 3))
            var a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0, d: UInt64 = 0
            var i = 0
            if total >> UInt64(k) <= UInt64(UInt32.max) {
                // Bounds the sum of all lanes, so 32-bit accumulators cannot overflow.
                var av = SIMD4<UInt32>.zero, bv = av, cv = av, dv = av
                while i + 4 <= n {
                    let u = load(base, i)
                    av &+= u &>> s0
                    bv &+= u &>> s1
                    cv &+= u &>> s2
                    dv &+= u &>> s3
                    i += 4
                }
                a = UInt64(av.wrappedSum()); b = UInt64(bv.wrappedSum())
                c = UInt64(cv.wrappedSum()); d = UInt64(dv.wrappedSum())
            }
            while i < n {
                let u = zigzag(base[i])
                a &+= UInt64(u &>> s0[0])
                b &+= UInt64(u &>> s1[0])
                c &+= UInt64(u &>> s2[0])
                d &+= UInt64(u &>> s3[0])
                i += 1
            }
            out[j] = a
            if j + 1 < count { out[j + 1] = b }
            if j + 2 < count { out[j + 2] = c }
            if j + 3 < count { out[j + 3] = d }
            j += 4
        }
    }

    /// `sum(u >> k)`. `total` is `sum(u)`.
    @inline(__always)
    private static func shiftedSum(_ base: UnsafePointer<Int32>, _ n: Int, _ total: UInt64, _ k: Int) -> UInt64 {
        var sum: UInt64 = 0
        var i = 0
        if total >> UInt64(k) <= UInt64(UInt32.max) {
            let shift = SIMD4<UInt32>(repeating: UInt32(k))
            var a = SIMD4<UInt32>.zero, b = a
            while i + 8 <= n {
                a &+= load(base, i) &>> shift
                b &+= load(base, i + 4) &>> shift
                i += 8
            }
            sum = UInt64((a &+ b).wrappedSum())
        }
        while i < n {
            sum &+= UInt64(zigzag(base[i]) &>> UInt32(k))
            i += 1
        }
        return sum
    }

    /// Best Rice and Rice2 codings of `n` residuals. `shifted(k)` returns `sum(u >> k)`.
    @inline(__always)
    private static func partitionCosts(
        _ n: Int, _ sum: UInt64, _ bits: UInt32, _ allowEscape: Bool, _ shifted: (Int) -> UInt64
    ) -> (short: RicePartition, long: RicePartition) {
        // A signed residual needs exactly as many raw bits as its folded value.
        let width = 32 - bits.leadingZeroBitCount
        let escape = allowEscape && width <= 31 ? 5 + n * width : Int.max
        var k = 0
        var cost = n + Int(sum)
        if let lo = firstParameter(sum, n) {
            k = lo
            cost = n * (1 + lo) + Int(shifted(lo))
            for next in (lo + 1)..<(lo + 3) where next <= 30 {
                let total = n * (1 + next) + Int(shifted(next))
                if total < cost { k = next; cost = total }
            }
        }
        let shortCost = k > 14 ? 15 * n + Int(shifted(14)) : cost
        let short = escape < shortCost
            ? RicePartition(parameter: 15, rawBits: width, bitCost: 4 + escape)
            : RicePartition(parameter: min(k, 14), rawBits: 0, bitCost: 4 + shortCost)
        let long = escape < cost
            ? RicePartition(parameter: 31, rawBits: width, bitCost: 5 + escape)
            : RicePartition(parameter: k, rawBits: 0, bitCost: 5 + cost)
        return (short, long)
    }

    @inline(__always)
    private static func partition(
        _ base: UnsafePointer<Int32>, _ n: Int, _ allowEscape: Bool
    ) -> (short: RicePartition, long: RicePartition) {
        let (sum, bits) = sumAndBits(base, n)
        return partitionCosts(n, sum, bits, allowEscape) { shiftedSum(base, n, sum, $0) }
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

        let orders = maxOrder >= 4 ? [maxOrder, 3, 0] : (maxOrder >= 2 ? [maxOrder, 0] : [0])
        let count = 1 << orders[0]
        let width = blocksize >> orders[0]
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count) { sums in
            var bits: UInt32 = 0
            var start = 0
            for p in 0..<count {
                let end = (p + 1) * width - predictorOrder
                let part = sumAndBits(rBase + start, end - start)
                sums[p] = part.sum
                bits |= part.bits
                start = end
            }
            let isRice2 = bits >= (1 << 15)
            let paramBits = isRice2 ? 5 : 4
            let maxK = isRice2 ? 30 : 14

            var bestBits = Int.max
            for order in orders {
                let step = orders[0] - order
                var total = 6 + (1 << order) * paramBits
                var offset = 0
                for p in 0..<(1 << order) {
                    let end = (p + 1) * (blocksize >> order) - predictorOrder
                    let n = end - offset
                    var sum: UInt64 = 0
                    for q in (p << step)..<((p + 1) << step) { sum &+= sums[q] }
                    if sum == 0 {
                        total += allowEscape ? min(n, 5) : n
                    } else {
                        let mean = max(UInt64(1), sum / UInt64(n))
                        let k = min(maxK, max(0, 63 - mean.leadingZeroBitCount))
                        total += Int(shiftedSum(rBase + offset, n, sum, k)) + n * (1 + k)
                    }
                    offset = end
                }
                bestBits = min(bestBits, total)
            }
            return bestBits
        }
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

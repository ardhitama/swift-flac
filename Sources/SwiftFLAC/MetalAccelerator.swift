import Foundation
#if canImport(Metal)
import Metal

/// Bit-exact Metal GPU compute evaluator for batch quantized LPC residual + partitioned Rice scoring.
/// Uses Apple Silicon unified memory (`.storageModeShared`), threadgroup-SRAM-tiled residual
/// computation, and 256-thread cooperative reduction for partitioned Rice/Rice2 scoring.
public final class MetalQLPEvaluator: @unchecked Sendable {
    public static let shared: MetalQLPEvaluator? = MetalQLPEvaluator()

    private struct GPUCandidate {
        var order: Int32
        var shift: Int32
        var maxPartitionOrder: Int32
        var headerBits: Int32
        var coeffs: (
            Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
            Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
            Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
            Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32
        )
    }

    private struct GPUParams {
        var blocksize: Int32
        var candidateCount: Int32
        var allowEscape: Int32
        var reserved: Int32
    }

    private struct GPUResult {
        var valid: Int32
        var residualBits: Int32
        var bestOrder: Int32
        var isRice2: Int32
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GPUCandidate {
        int order;
        int shift;
        int maxPartitionOrder;
        int headerBits;
        int coeffs[32];
    };

    struct GPUParams {
        int blocksize;
        int candidateCount;
        int allowEscape;
        int reserved;
    };

    struct GPUResult {
        int valid;
        int residualBits;
        int bestOrder;
        int isRice2;
    };

    inline uint zigzag_u32(int r) {
        if (r >= 0) {
            return (uint(r) << 1);
        } else {
            return ((uint(~r) << 1) | 1u);
        }
    }

    // Kernel 1: Threadgroup-SRAM-tiled exact 64-bit integer FLAC LPC residual calculation.
    // Threadgroup size: (256, 1, 1); Grid in threadgroups: (ceil(n / 256), candidateCount, 1).
    kernel void qlp_compute_residuals_tiled(
        device const int* samples [[buffer(0)]],
        device const GPUCandidate* candidates [[buffer(1)]],
        constant GPUParams& params [[buffer(2)]],
        device int* residuals [[buffer(3)]],
        device atomic_int* invalidFlags [[buffer(4)]],
        uint tid [[thread_index_in_threadgroup]],
        uint2 tgid [[threadgroup_position_in_grid]]
    ) {
        int candIdx = int(tgid.y);
        if (candIdx >= params.candidateCount) return;

        int n = params.blocksize;
        int order = candidates[candIdx].order;
        int shift = candidates[candIdx].shift;
        int tileBase = int(tgid.x) * 256;

        threadgroup int sCoeffs[32];
        threadgroup int sTile[288]; // 32-sample left halo + 256 tile samples

        if (int(tid) < order) {
            sCoeffs[tid] = candidates[candIdx].coeffs[tid];
        }
        if (tid < 32u) {
            int haloIdx = tileBase - 32 + int(tid);
            sTile[tid] = (haloIdx >= 0 && haloIdx < n) ? samples[haloIdx] : 0;
        }
        int mainIdx = tileBase + int(tid);
        sTile[32 + tid] = (mainIdx < n) ? samples[mainIdx] : 0;

        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (mainIdx < order || mainIdx >= n) return;

        long sum = 0;
        int center = 32 + int(tid);
        for (int j = 0; j < order; ++j) {
            sum += long(sCoeffs[j]) * long(sTile[center - 1 - j]);
        }
        long pred = sum >> shift;
        long r = long(sTile[center]) - pred;
        long outOffset = long(candIdx) * long(n) + long(mainIdx - order);
        if (r <= -2147483648L || r > 2147483647L) {
            atomic_store_explicit(&invalidFlags[candIdx], 1, memory_order_relaxed);
            residuals[outOffset] = 0;
        } else {
            residuals[outOffset] = int(r);
        }
    }

    // Split each sum into two exact uint reductions. At most 256 lanes
    // contribute and a FLAC block has at most 65535 folded 32-bit values.
    inline ulong sum_folded(ulong value) {
        uint low = simd_sum(uint(value & 0xffffffUL));
        uint high = simd_sum(uint(value >> 24));
        return ulong(low) + (ulong(high) << 24);
    }

    // Kernel 2: 256-thread cooperative exact partitioned Rice / Rice2 bit-cost calculation.
    // 1 threadgroup of 256 threads per candidate:
    // Use the whole threadgroup for 1..4 partitions. For larger
    // counts reduce each partition in one SIMD group, or one lane
    // for very short partitions.
    kernel void qlp_score_rice_coop(
        device const int* residuals [[buffer(0)]],
        device const GPUCandidate* candidates [[buffer(1)]],
        constant GPUParams& params [[buffer(2)]],
        device const int* invalidFlags [[buffer(3)]],
        device GPUResult* results [[buffer(4)]],
        uint tid [[thread_index_in_threadgroup]],
        uint simdWidth [[threads_per_simdgroup]],
        uint tgid [[threadgroup_position_in_grid]]
    ) {
        int candIdx = int(tgid);
        if (candIdx >= params.candidateCount) return;

        if (invalidFlags[candIdx] != 0) {
            if (tid == 0u) {
                results[candIdx] = { 0, 0x7FFFFFFF, 0, 0 };
            }
            return;
        }

        int blocksize = params.blocksize;
        int order = candidates[candIdx].order;
        int maxOrder = candidates[candIdx].maxPartitionOrder;
        bool allowEscape = (params.allowEscape != 0);
        device const int* base = residuals + (long(candIdx) * long(blocksize));

        threadgroup ulong shA[256];
        threadgroup ulong shB[256];
        threadgroup ulong shC[256];
        threadgroup uint shMax[256];
        threadgroup long shBestBits;
        threadgroup int shBreak;

        long bestBits = 0x7FFFFFFFFFFFFFFFL;
        int bestOrder = 0;
        int bestRice2 = 0;

        if (tid == 0u) {
            shBestBits = bestBits;
            shBreak = 0;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (int pOrder = 0; pOrder <= maxOrder; ++pOrder) {
            bestBits = shBestBits;
            int count = 1 << pOrder;
            int width = blocksize >> pOrder;
            long lowerBound = 6L + long(count) * 4L + long(count - 1) * long(min(5, width));
            if (lowerBound >= bestBits) break;

            long shortTotal = 6L;
            long longTotal = 6L;

            if (count <= 4) {
                // Sample-parallel path: all 256 threads cooperate on each partition.
                int start = 0;
                for (int p = 0; p < count; ++p) {
                    int end = (p + 1) * width - order;
                    int n = end - start;

                    ulong localSum = 0UL;
                    uint localMax = 0u;
                    for (int i = start + int(tid); i < end; i += 256) {
                        uint u = zigzag_u32(base[i]);
                        localSum += ulong(u);
                        localMax = max(localMax, u);
                    }
                    shA[tid] = localSum;
                    shMax[tid] = localMax;
                    threadgroup_barrier(mem_flags::mem_threadgroup);

                    for (uint s = 128u; s > 0u; s >>= 1u) {
                        if (tid < s) {
                            shA[tid] += shA[tid + s];
                            shMax[tid] = max(shMax[tid], shMax[tid + s]);
                        }
                        threadgroup_barrier(mem_flags::mem_threadgroup);
                    }

                    ulong totalSum = shA[0];
                    uint largest = shMax[0];
                    // Ensure every warp has read shA[0]/shMax[0] before reusing shA in Pass 2.
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                    int widthBits = (largest == 0u) ? 0 : (32 - clz(largest));
                    long escapeCost = (allowEscape && widthBits <= 31)
                        ? (5L + long(n) * long(widthBits))
                        : 0x3FFFFFFFFFFFFFFFL;

                    int k = 0;
                    long cost = long(n) + long(totalSum);
                    long cost14 = 0L;

                    if (totalSum > ulong(n)) {
                        ulong mean = totalSum / ulong(n);
                        int lo = clamp(62 - int(clz(mean)), 0, 30);

                        ulong la = 0UL, lb = 0UL, lc = 0UL;
                        for (int i = start + int(tid); i < end; i += 256) {
                            uint q = zigzag_u32(base[i]) >> uint(lo);
                            la += ulong(q);
                            lb += ulong(q >> 1);
                            lc += ulong(q >> 2);
                        }
                        shA[tid] = la;
                        shB[tid] = lb;
                        shC[tid] = lc;
                        threadgroup_barrier(mem_flags::mem_threadgroup);

                        for (uint s = 128u; s > 0u; s >>= 1u) {
                            if (tid < s) {
                                shA[tid] += shA[tid + s];
                                shB[tid] += shB[tid + s];
                                shC[tid] += shC[tid + s];
                            }
                            threadgroup_barrier(mem_flags::mem_threadgroup);
                        }

                        k = lo;
                        cost = long(n) * long(1 + lo) + long(shA[0]);
                        long nextCost = long(n) * long(2 + lo) + long(shB[0]);
                        if (lo < 30 && nextCost < cost) {
                            k = lo + 1;
                            cost = nextCost;
                        }
                        long lastCost = long(n) * long(3 + lo) + long(shC[0]);
                        if (lo < 29 && lastCost < cost) {
                            k = lo + 2;
                            cost = lastCost;
                        }
                        // Ensure every warp has read shA[0]/shB[0]/shC[0] before reusing shA for q14.
                        threadgroup_barrier(mem_flags::mem_threadgroup);

                        if (k > 14) {
                            ulong lq14 = 0UL;
                            for (int i = start + int(tid); i < end; i += 256) {
                                lq14 += ulong(zigzag_u32(base[i]) >> 14u);
                            }
                            shA[tid] = lq14;
                            threadgroup_barrier(mem_flags::mem_threadgroup);
                            for (uint s = 128u; s > 0u; s >>= 1u) {
                                if (tid < s) {
                                    shA[tid] += shA[tid + s];
                                }
                                threadgroup_barrier(mem_flags::mem_threadgroup);
                            }
                            cost14 = 15L * long(n) + long(shA[0]);
                        }
                    }

                    if (tid == 0u) {
                        long shortCost = (k > 14) ? cost14 : cost;
                        shortTotal += 4L + min(escapeCost, shortCost);
                        longTotal += 5L + min(escapeCost, cost);
                        shBreak = (shortTotal >= bestBits && longTotal >= bestBits) ? 1 : 0;
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                    if (shBreak != 0) break;
                    start = end;
                }
            } else {
                // Long partitions benefit from coalesced reads. Every lane
                // in a group follows the same branch after each reduction.
                int team = width >= 16 ? int(simdWidth) : 1;
                int lane = int(tid) % team;
                ulong myShort = 0UL;
                ulong myLong = 0UL;
                for (int p = int(tid) / team; p < count; p += 256 / team) {
                    int start = max(0, p * width - order);
                    int end = (p + 1) * width - order;
                    int n = end - start;

                    ulong sum = 0UL;
                    uint largest = 0u;
                    for (int i = start + lane; i < end; i += team) {
                        uint u = zigzag_u32(base[i]);
                        sum += ulong(u);
                        largest = max(largest, u);
                    }
                    if (team > 1) {
                        sum = sum_folded(sum);
                        largest = simd_max(largest);
                    }
                    int widthBits = (largest == 0u) ? 0 : (32 - clz(largest));
                    long escapeCost = (allowEscape && widthBits <= 31)
                        ? (5L + long(n) * long(widthBits))
                        : 0x3FFFFFFFFFFFFFFFL;

                    int k = 0;
                    long cost = long(n) + long(sum);
                    long cost14 = 0L;
                    if (sum > ulong(n)) {
                        ulong mean = sum / ulong(n);
                        int lo = clamp(62 - int(clz(mean)), 0, 30);
                        ulong a = 0UL, b = 0UL, c = 0UL;
                        for (int i = start + lane; i < end; i += team) {
                            uint q = zigzag_u32(base[i]) >> uint(lo);
                            a += ulong(q);
                            b += ulong(q >> 1);
                            c += ulong(q >> 2);
                        }
                        if (team > 1) {
                            a = sum_folded(a);
                            b = sum_folded(b);
                            c = sum_folded(c);
                        }
                        k = lo;
                        cost = long(n) * long(1 + lo) + long(a);
                        long nextCost = long(n) * long(2 + lo) + long(b);
                        if (lo < 30 && nextCost < cost) { k = lo + 1; cost = nextCost; }
                        long lastCost = long(n) * long(3 + lo) + long(c);
                        if (lo < 29 && lastCost < cost) { k = lo + 2; cost = lastCost; }
                        if (k > 14) {
                            ulong q14 = 0UL;
                            for (int i = start + lane; i < end; i += team) {
                                q14 += ulong(zigzag_u32(base[i]) >> 14u);
                            }
                            if (team > 1) q14 = sum_folded(q14);
                            cost14 = 15L * long(n) + long(q14);
                        }
                    }
                    if (lane != 0) continue;
                    long shortCost = (k > 14) ? cost14 : cost;
                    myShort += ulong(4L + min(escapeCost, shortCost));
                    myLong += ulong(5L + min(escapeCost, cost));
                }
                shA[tid] = myShort;
                shB[tid] = myLong;
                threadgroup_barrier(mem_flags::mem_threadgroup);

                for (uint s = 128u; s > 0u; s >>= 1u) {
                    if (tid < s) {
                        shA[tid] += shA[tid + s];
                        shB[tid] += shB[tid + s];
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                }
                if (tid == 0u) {
                    shortTotal = 6L + long(shA[0]);
                    longTotal = 6L + long(shB[0]);
                }
            }

            if (tid == 0u) {
                if (shortTotal < bestBits) {
                    bestBits = shortTotal;
                    bestOrder = pOrder;
                    bestRice2 = 0;
                }
                if (longTotal < bestBits) {
                    bestBits = longTotal;
                    bestOrder = pOrder;
                    bestRice2 = 1;
                }
                shBestBits = bestBits;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        if (tid == 0u) {
            int clamped = (shBestBits > 0x7FFFFFFFL) ? 0x7FFFFFFF : int(shBestBits);
            results[candIdx] = { 1, clamped, bestOrder, bestRice2 };
        }
    }
    """

    private final class BufferSlot {
        var samplesBuf: MTLBuffer?
        var candBuf: MTLBuffer?
        var resBuf: MTLBuffer?
        var invalidBuf: MTLBuffer?
        var outBuf: MTLBuffer?

        func ensure(_ slot: inout MTLBuffer?, device: MTLDevice, minBytes: Int, options: MTLResourceOptions) -> MTLBuffer? {
            if let existing = slot, existing.length >= minBytes {
                return existing
            }
            let cap = max(4096, nextPow2(minBytes))
            guard let buf = device.makeBuffer(length: cap, options: options) else { return nil }
            slot = buf
            return buf
        }

        private func nextPow2(_ x: Int) -> Int {
            var v = 1
            while v < x { v <<= 1 }
            return v
        }
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let residualsPipeline: MTLComputePipelineState
    private let ricePipeline: MTLComputePipelineState
    private let gpuSemaphore = DispatchSemaphore(value: 4)
    private let lock = NSLock()
    private var freeSlots: [BufferSlot] = (0..<4).map { _ in BufferSlot() }
    private var totalDispatches: Int = 0

    private init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue()
        else {
            return nil
        }
        let options = MTLCompileOptions()
        if #available(macOS 15.0, *) {
            options.mathMode = .safe
        }
        guard let library = try? dev.makeLibrary(source: Self.shaderSource, options: options),
              let resFn = library.makeFunction(name: "qlp_compute_residuals_tiled"),
              let riceFn = library.makeFunction(name: "qlp_score_rice_coop"),
              let resPipe = try? dev.makeComputePipelineState(function: resFn),
              let ricePipe = try? dev.makeComputePipelineState(function: riceFn)
        else {
            return nil
        }
        self.device = dev
        self.commandQueue = queue
        self.residualsPipeline = resPipe
        self.ricePipeline = ricePipe
    }

    public var dispatchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalDispatches
    }

    /// Evaluates `candidates` on `samples` in parallel on the Metal GPU, returning exact
    /// bit-identical validity and Rice/Rice2 residual bit costs.
    /// When `nonBlocking` is true, returns `nil` immediately if all GPU slots are busy so
    /// caller threads stay active on SIMD CPU cores instead of blocking on `gpuSemaphore`.
    public func evaluateBatch(
        samples: [Int32],
        candidates: [BatchQLPCandidate],
        maxPartitionOrder: Int,
        allowEscape: Bool,
        nonBlocking: Bool = false
    ) -> [BatchQLPEvalResult]? {
        let n = samples.count
        let m = candidates.count
        guard n > 0, m > 0 else { return [] }

        // Keep per-dispatch temporary residual buffer bounded (~64 MB max) by chunking huge batches.
        let maxChunkCandidates = max(1, min(m, (16 * 1024 * 1024) / max(1, n)))
        if m > maxChunkCandidates {
            var all: [BatchQLPEvalResult] = []
            all.reserveCapacity(m)
            var offset = 0
            while offset < m {
                let end = min(m, offset + maxChunkCandidates)
                guard let part = evaluateSingleChunk(
                    samples: samples,
                    candidates: Array(candidates[offset..<end]),
                    maxPartitionOrder: maxPartitionOrder,
                    allowEscape: allowEscape,
                    nonBlocking: nonBlocking
                ) else { return nil }
                all.append(contentsOf: part)
                offset = end
            }
            return all
        }

        return evaluateSingleChunk(
            samples: samples,
            candidates: candidates,
            maxPartitionOrder: maxPartitionOrder,
            allowEscape: allowEscape,
            nonBlocking: nonBlocking
        )
    }

    private func evaluateSingleChunk(
        samples: [Int32],
        candidates: [BatchQLPCandidate],
        maxPartitionOrder: Int,
        allowEscape: Bool,
        nonBlocking: Bool = false
    ) -> [BatchQLPEvalResult]? {
        if nonBlocking {
            guard gpuSemaphore.wait(timeout: .now()) == .success else { return nil }
        } else {
            gpuSemaphore.wait()
        }
        lock.lock()
        let slot = freeSlots.removeLast()
        lock.unlock()
        defer {
            lock.lock()
            freeSlots.append(slot)
            lock.unlock()
            gpuSemaphore.signal()
        }
        let n = samples.count
        let m = candidates.count

        var packed = [GPUCandidate]()
        packed.reserveCapacity(m)
        for cand in candidates {
            let qlp = cand.qlp
            var cArr = [Int32](repeating: 0, count: 32)
            for i in 0..<min(32, qlp.coeffs.count) { cArr[i] = qlp.coeffs[i] }
            let maxP = RiceCoder.maxValidPartitionOrder(
                blocksize: n,
                predictorOrder: qlp.order,
                maxAllowedOrder: maxPartitionOrder
            )
            let tuple: (
                Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
                Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
                Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
                Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32
            ) = (
                cArr[0], cArr[1], cArr[2], cArr[3], cArr[4], cArr[5], cArr[6], cArr[7],
                cArr[8], cArr[9], cArr[10], cArr[11], cArr[12], cArr[13], cArr[14], cArr[15],
                cArr[16], cArr[17], cArr[18], cArr[19], cArr[20], cArr[21], cArr[22], cArr[23],
                cArr[24], cArr[25], cArr[26], cArr[27], cArr[28], cArr[29], cArr[30], cArr[31]
            )
            packed.append(GPUCandidate(
                order: Int32(qlp.order),
                shift: Int32(qlp.shift),
                maxPartitionOrder: Int32(maxP),
                headerBits: Int32(cand.headerBits),
                coeffs: tuple
            ))
        }

        var params = GPUParams(
            blocksize: Int32(n),
            candidateCount: Int32(m),
            allowEscape: allowEscape ? 1 : 0,
            reserved: 0
        )

        let samplesByteCount = n * MemoryLayout<Int32>.stride
        let candByteCount = m * MemoryLayout<GPUCandidate>.stride
        let resByteCount = m * n * MemoryLayout<Int32>.stride
        let invalidByteCount = m * MemoryLayout<Int32>.stride
        let outByteCount = m * MemoryLayout<GPUResult>.stride

        guard let samplesBuf = slot.ensure(&slot.samplesBuf, device: device, minBytes: samplesByteCount, options: .storageModeShared),
              let candBuf = slot.ensure(&slot.candBuf, device: device, minBytes: candByteCount, options: .storageModeShared),
              let resBuf = slot.ensure(&slot.resBuf, device: device, minBytes: resByteCount, options: .storageModePrivate),
              let invalidBuf = slot.ensure(&slot.invalidBuf, device: device, minBytes: invalidByteCount, options: .storageModeShared),
              let outBuf = slot.ensure(&slot.outBuf, device: device, minBytes: outByteCount, options: .storageModeShared),
              let cmdBuf = commandQueue.makeCommandBuffer()
        else {
            return nil
        }

        samples.withUnsafeBytes { raw in
            if let src = raw.baseAddress { memcpy(samplesBuf.contents(), src, samplesByteCount) }
        }
        packed.withUnsafeBytes { raw in
            if let src = raw.baseAddress { memcpy(candBuf.contents(), src, candByteCount) }
        }
        memset(invalidBuf.contents(), 0, invalidByteCount)

        guard let enc1 = cmdBuf.makeComputeCommandEncoder() else { return nil }
        enc1.setComputePipelineState(residualsPipeline)
        enc1.setBuffer(samplesBuf, offset: 0, index: 0)
        enc1.setBuffer(candBuf, offset: 0, index: 1)
        enc1.setBytes(&params, length: MemoryLayout<GPUParams>.stride, index: 2)
        enc1.setBuffer(resBuf, offset: 0, index: 3)
        enc1.setBuffer(invalidBuf, offset: 0, index: 4)
        let numSampleTiles = (n + 255) / 256
        enc1.dispatchThreadgroups(
            MTLSize(width: numSampleTiles, height: m, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
        enc1.endEncoding()

        guard let enc2 = cmdBuf.makeComputeCommandEncoder() else { return nil }
        enc2.setComputePipelineState(ricePipeline)
        enc2.setBuffer(resBuf, offset: 0, index: 0)
        enc2.setBuffer(candBuf, offset: 0, index: 1)
        enc2.setBytes(&params, length: MemoryLayout<GPUParams>.stride, index: 2)
        enc2.setBuffer(invalidBuf, offset: 0, index: 3)
        enc2.setBuffer(outBuf, offset: 0, index: 4)
        enc2.dispatchThreadgroups(
            MTLSize(width: m, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
        enc2.endEncoding()

        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        guard cmdBuf.status == .completed else { return nil }

        lock.lock()
        totalDispatches += 1
        lock.unlock()

        let outPtr = outBuf.contents().bindMemory(to: GPUResult.self, capacity: m)
        var results = [BatchQLPEvalResult]()
        results.reserveCapacity(m)
        for i in 0..<m {
            let r = outPtr[i]
            if r.valid != 0 {
                let rBits = Int(r.residualBits)
                results.append(BatchQLPEvalResult(
                    valid: true,
                    residualBits: rBits,
                    totalBits: candidates[i].headerBits + rBits
                ))
            } else {
                results.append(BatchQLPEvalResult(valid: false, residualBits: Int.max, totalBits: Int.max))
            }
        }
        return results
    }
}
#endif

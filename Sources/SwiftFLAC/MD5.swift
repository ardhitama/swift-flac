/// Pure Swift RFC 1321 MD5 digest for FLAC STREAMINFO integrity checksums.
public struct MD5 {
    private static let shifts: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ]

    private static let constants: [UInt32] = [
        0xD76AA478, 0xE8C7B756, 0x242070DB, 0xC1BDCEEE,
        0xF57C0FAF, 0x4787C62A, 0xA8304613, 0xFD469501,
        0x698098D8, 0x8B44F7AF, 0xFFFF5BB1, 0x895CD7BE,
        0x6B901122, 0xFD987193, 0xA679438E, 0x49B40821,
        0xF61E2562, 0xC040B340, 0x265E5A51, 0xE9B6C7AA,
        0xD62F105D, 0x02441453, 0xD8A1E681, 0xE7D3FBC8,
        0x21E1CDE6, 0xC33707D6, 0xF4D50D87, 0x455A14ED,
        0xA9E3E905, 0xFCEFA3F8, 0x676F02D9, 0x8D2A4C8A,
        0xFFFA3942, 0x8771F681, 0x6D9D6122, 0xFDE5380C,
        0xA4BEEA44, 0x4BDECFA9, 0xF6BB4B60, 0xBEBFBC70,
        0x289B7EC6, 0xEAA127FA, 0xD4EF3085, 0x04881D05,
        0xD9D4D039, 0xE6DB99E5, 0x1FA27CF8, 0xC4AC5665,
        0xF4292244, 0x432AFF97, 0xAB9423A7, 0xFC93A039,
        0x655B59C3, 0x8F0CCC92, 0xFFEFF47D, 0x85845DD1,
        0x6FA87E4F, 0xFE2CE6E0, 0xA3014314, 0x4E0811A1,
        0xF7537E82, 0xBD3AF235, 0x2AD7D2BB, 0xEB86D391,
    ]

    private var a0: UInt32 = 0x67452301
    private var b0: UInt32 = 0xEFCDAB89
    private var c0: UInt32 = 0x98BADCFE
    private var d0: UInt32 = 0x10325476
    private var buffer = [UInt8](repeating: 0, count: 64)
    private var bufferCount = 0
    private var totalBytes: UInt64 = 0

    public init() {}

    public mutating func update(_ data: UnsafeRawBufferPointer) {
        guard let base = data.baseAddress, data.count > 0 else { return }
        totalBytes &+= UInt64(data.count)
        var offset = 0
        var remaining = data.count

        if bufferCount > 0 {
            let take = min(64 - bufferCount, remaining)
            buffer.withUnsafeMutableBytes { dst in
                dst.baseAddress!.advanced(by: bufferCount).copyMemory(from: base, byteCount: take)
            }
            bufferCount += take
            offset += take
            remaining -= take
            if bufferCount == 64 {
                buffer.withUnsafeBytes { processBlock($0.baseAddress!) }
                bufferCount = 0
            }
        }

        while remaining >= 64 {
            processBlock(base.advanced(by: offset))
            offset += 64
            remaining -= 64
        }

        if remaining > 0 {
            buffer.withUnsafeMutableBytes { dst in
                dst.baseAddress!.copyMemory(from: base.advanced(by: offset), byteCount: remaining)
            }
            bufferCount = remaining
        }
    }

    public mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { update($0) }
    }

    public mutating func finalize() -> [UInt8] {
        let bitLen = totalBytes &* 8
        var padByte: [UInt8] = [0x80]
        update(padByte)
        let padZerosCount = (bufferCount <= 56) ? (56 - bufferCount) : (120 - bufferCount)
        if padZerosCount > 0 {
            padByte = [UInt8](repeating: 0, count: padZerosCount)
            update(padByte)
        }
        var lenBytes = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 {
            lenBytes[i] = UInt8(truncatingIfNeeded: bitLen >> (UInt64(i) * 8))
        }
        update(lenBytes)

        var digest = [UInt8](repeating: 0, count: 16)
        for (idx, word) in [a0, b0, c0, d0].enumerated() {
            digest[idx * 4 + 0] = UInt8(truncatingIfNeeded: word)
            digest[idx * 4 + 1] = UInt8(truncatingIfNeeded: word >> 8)
            digest[idx * 4 + 2] = UInt8(truncatingIfNeeded: word >> 16)
            digest[idx * 4 + 3] = UInt8(truncatingIfNeeded: word >> 24)
        }
        return digest
    }

    private mutating func processBlock(_ block: UnsafeRawPointer) {
        var m = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            let b0 = UInt32(block.load(fromByteOffset: i * 4 + 0, as: UInt8.self))
            let b1 = UInt32(block.load(fromByteOffset: i * 4 + 1, as: UInt8.self))
            let b2 = UInt32(block.load(fromByteOffset: i * 4 + 2, as: UInt8.self))
            let b3 = UInt32(block.load(fromByteOffset: i * 4 + 3, as: UInt8.self))
            m[i] = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
        }

        var a = a0
        var b = b0
        var c = c0
        var d = d0

        for i in 0..<64 {
            let f: UInt32
            let g: Int
            if i < 16 {
                f = (b & c) | ((~b) & d)
                g = i
            } else if i < 32 {
                f = (d & b) | ((~d) & c)
                g = (5 * i + 1) & 15
            } else if i < 48 {
                f = b ^ c ^ d
                g = (3 * i + 5) & 15
            } else {
                f = c ^ (b | (~d))
                g = (7 * i) & 15
            }
            let sum = a &+ f &+ MD5.constants[i] &+ m[g]
            let s = MD5.shifts[i]
            let rotated = (sum << s) | (sum >> (32 - s))
            a = d
            d = c
            c = b
            b = b &+ rotated
        }

        a0 &+= a
        b0 &+= b
        c0 &+= c
        d0 &+= d
    }

    /// Computes RFC 9639 STREAMINFO MD5 over planar signed samples (interleaved little-endian PCM).
    public static func flacPCMDigest(channels: [[Int32]], bitsPerSample: Int, frameCount: Int) -> [UInt8] {
        var md5 = MD5()
        let numChannels = channels.count
        let bytesPerSample = (bitsPerSample + 7) / 8
        let chunkFrames = 4096
        var scratch = [UInt8](repeating: 0, count: chunkFrames * numChannels * bytesPerSample)

        var frameOffset = 0
        while frameOffset < frameCount {
            let n = min(chunkFrames, frameCount - frameOffset)
            var out = 0
            switch bytesPerSample {
            case 1:
                for i in frameOffset..<(frameOffset + n) {
                    for ch in 0..<numChannels {
                        scratch[out] = UInt8(truncatingIfNeeded: channels[ch][i])
                        out += 1
                    }
                }
            case 2:
                for i in frameOffset..<(frameOffset + n) {
                    for ch in 0..<numChannels {
                        let s = channels[ch][i]
                        scratch[out] = UInt8(truncatingIfNeeded: s)
                        scratch[out + 1] = UInt8(truncatingIfNeeded: s >> 8)
                        out += 2
                    }
                }
            case 3:
                for i in frameOffset..<(frameOffset + n) {
                    for ch in 0..<numChannels {
                        let s = channels[ch][i]
                        scratch[out] = UInt8(truncatingIfNeeded: s)
                        scratch[out + 1] = UInt8(truncatingIfNeeded: s >> 8)
                        scratch[out + 2] = UInt8(truncatingIfNeeded: s >> 16)
                        out += 3
                    }
                }
            case 4:
                for i in frameOffset..<(frameOffset + n) {
                    for ch in 0..<numChannels {
                        let s = channels[ch][i]
                        scratch[out] = UInt8(truncatingIfNeeded: s)
                        scratch[out + 1] = UInt8(truncatingIfNeeded: s >> 8)
                        scratch[out + 2] = UInt8(truncatingIfNeeded: s >> 16)
                        scratch[out + 3] = UInt8(truncatingIfNeeded: s >> 24)
                        out += 4
                    }
                }
            default:
                preconditionFailure("Unsupported bytesPerSample: \(bytesPerSample)")
            }
            scratch.withUnsafeBytes { buf in
                md5.update(UnsafeRawBufferPointer(rebasing: buf[0..<out]))
            }
            frameOffset += n
        }
        return md5.finalize()
    }
}

import Foundation

/// RFC 9639 CRC-8 (poly 0x07, init 0) and CRC-16 (poly 0x8005, init 0).
public enum FLACCRC {
    private static let crc8Table: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt8(i)
            for _ in 0..<8 {
                if (crc & 0x80) != 0 {
                    crc = (crc << 1) ^ 0x07
                } else {
                    crc <<= 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    private static let crc16Table: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x8005
                } else {
                    crc <<= 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    public static func crc8(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt8 {
        var crc: UInt8 = 0
        let table = crc8Table
        for b in bytes {
            crc = table[Int(crc ^ b)]
        }
        return crc
    }

    public static func crc8(_ bytes: [UInt8]) -> UInt8 {
        bytes.withUnsafeBufferPointer { crc8($0) }
    }

    public static func crc16(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        let table = crc16Table
        for b in bytes {
            let idx = Int(((crc >> 8) ^ UInt16(b)) & 0xFF)
            crc = (crc << 8) ^ table[idx]
        }
        return crc
    }

    public static func crc16(_ bytes: [UInt8]) -> UInt16 {
        bytes.withUnsafeBufferPointer { crc16($0) }
    }
}

/// Fast big-endian bit writer for FLAC streams.
public struct BitWriter {
    public private(set) var bytes: [UInt8] = []
    private var accumulator: UInt64 = 0
    private var bitCount: Int = 0 // Number of valid bits in top of accumulator (0..63)

    public init(capacity: Int = 0) {
        if capacity > 0 {
            bytes.reserveCapacity(capacity)
        }
    }

    public var totalBits: Int {
        bytes.count * 8 + bitCount
    }

    public mutating func reset() {
        bytes.removeAll(keepingCapacity: true)
        accumulator = 0
        bitCount = 0
    }

    public mutating func writeBits(_ value: UInt64, count: Int) {
        precondition(count >= 0 && count <= 64)
        if count == 0 { return }
        let mask: UInt64 = (count == 64) ? ~0 : ((1 << UInt64(count)) - 1)
        let v = value & mask

        let space = 64 - bitCount
        if count < space {
            accumulator |= v << UInt64(space - count)
            bitCount += count
        } else {
            // Fill accumulator to 64 bits and flush 8 bytes.
            let rem = count - space
            accumulator |= (rem == 0) ? v : (v >> UInt64(rem))
            flushFullAccumulator()
            if rem > 0 {
                accumulator = v << UInt64(64 - rem)
                bitCount = rem
            }
        }
    }

    public mutating func writeSigned(_ value: Int64, bits: Int) {
        precondition(bits >= 1 && bits <= 64)
        let mask: UInt64 = (bits == 64) ? ~0 : ((1 << UInt64(bits)) - 1)
        writeBits(UInt64(bitPattern: value) & mask, count: bits)
    }

    public mutating func writeUnsigned(_ value: UInt64, bits: Int) {
        writeBits(value, count: bits)
    }

    public mutating func writeByte(_ byte: UInt8) {
        if bitCount == 0 {
            bytes.append(byte)
        } else {
            writeBits(UInt64(byte), count: 8)
        }
    }

    public mutating func writeBytes(_ data: [UInt8]) {
        if bitCount == 0 {
            bytes.append(contentsOf: data)
        } else {
            for b in data {
                writeBits(UInt64(b), count: 8)
            }
        }
    }

    public mutating func writeZeros(_ count: Int) {
        var remaining = count
        while remaining >= 64 {
            writeBits(0, count: 64)
            remaining -= 64
        }
        if remaining > 0 {
            writeBits(0, count: remaining)
        }
    }

    /// Writes `q` zero bits followed by a single `1` bit (FLAC unary coding).
    public mutating func writeUnary(_ q: UInt32) {
        var remaining = Int(q)
        while remaining >= 32 {
            writeBits(0, count: 32)
            remaining -= 32
        }
        writeBits(1, count: remaining + 1)
    }

    /// Writes a Rice-coded signed residual value with parameter `k`.
    public mutating func writeRiceSigned(_ residual: Int32, parameter k: Int) {
        let u: UInt32
        if residual >= 0 {
            u = UInt32(bitPattern: residual) << 1
        } else {
            // Avoid overflow on Int32.min: (-1) -> 1, (-2) -> 3, ..., Int32.min -> UInt32.max.
            u = (UInt32(bitPattern: ~residual) << 1) | 1
        }
        let q = u >> UInt32(k)
        if q < 31 {
            // Fast path: unary + 1 + remainder in one writeBits call if small enough.
            let total = Int(q) + 1 + k
            if total <= 64 {
                let remMask: UInt64 = (k == 0) ? 0 : ((1 << UInt64(k)) - 1)
                let val = (UInt64(1) << UInt64(k)) | (UInt64(u) & remMask)
                writeBits(val, count: total)
                return
            }
        }
        writeUnary(q)
        if k > 0 {
            writeBits(UInt64(u), count: k)
        }
    }

    /// Writes a FLAC UTF-8-like coded 36-bit unsigned integer (1..7 bytes).
    public mutating func writeUTF8(_ value: UInt64) {
        if value <= 0x7F {
            writeByte(UInt8(value))
        } else if value <= 0x7FF {
            writeByte(0xC0 | UInt8(value >> 6))
            writeByte(0x80 | UInt8(value & 0x3F))
        } else if value <= 0xFFFF {
            writeByte(0xE0 | UInt8(value >> 12))
            writeByte(0x80 | UInt8((value >> 6) & 0x3F))
            writeByte(0x80 | UInt8(value & 0x3F))
        } else if value <= 0x1FFFFF {
            writeByte(0xF0 | UInt8(value >> 18))
            writeByte(0x80 | UInt8((value >> 12) & 0x3F))
            writeByte(0x80 | UInt8((value >> 6) & 0x3F))
            writeByte(0x80 | UInt8(value & 0x3F))
        } else if value <= 0x3FFFFFF {
            writeByte(0xF8 | UInt8(value >> 24))
            writeByte(0x80 | UInt8((value >> 18) & 0x3F))
            writeByte(0x80 | UInt8((value >> 12) & 0x3F))
            writeByte(0x80 | UInt8((value >> 6) & 0x3F))
            writeByte(0x80 | UInt8(value & 0x3F))
        } else if value <= 0x7FFFFFFF {
            writeByte(0xFC | UInt8(value >> 30))
            writeByte(0x80 | UInt8((value >> 24) & 0x3F))
            writeByte(0x80 | UInt8((value >> 18) & 0x3F))
            writeByte(0x80 | UInt8((value >> 12) & 0x3F))
            writeByte(0x80 | UInt8((value >> 6) & 0x3F))
            writeByte(0x80 | UInt8(value & 0x3F))
        } else {
            precondition(value <= 0xFFFFFFFFF, "FLAC UTF-8 sample number exceeds 36 bits")
            writeByte(0xFE)
            writeByte(0x80 | UInt8((value >> 30) & 0x3F))
            writeByte(0x80 | UInt8((value >> 24) & 0x3F))
            writeByte(0x80 | UInt8((value >> 18) & 0x3F))
            writeByte(0x80 | UInt8((value >> 12) & 0x3F))
            writeByte(0x80 | UInt8((value >> 6) & 0x3F))
            writeByte(0x80 | UInt8(value & 0x3F))
        }
    }

    /// Zero-pads the current partial byte to a byte boundary.
    public mutating func alignToByteWithZeros() {
        let rem = bitCount & 7
        if rem != 0 {
            let pad = 8 - rem
            // Upper bits after bitCount are already zero.
            bitCount += pad
        }
        flushCompleteBytes()
    }

    @inline(__always)
    private mutating func flushFullAccumulator() {
        let a = accumulator
        bytes.append(UInt8(truncatingIfNeeded: a >> 56))
        bytes.append(UInt8(truncatingIfNeeded: a >> 48))
        bytes.append(UInt8(truncatingIfNeeded: a >> 40))
        bytes.append(UInt8(truncatingIfNeeded: a >> 32))
        bytes.append(UInt8(truncatingIfNeeded: a >> 24))
        bytes.append(UInt8(truncatingIfNeeded: a >> 16))
        bytes.append(UInt8(truncatingIfNeeded: a >> 8))
        bytes.append(UInt8(truncatingIfNeeded: a))
        accumulator = 0
        bitCount = 0
    }

    @inline(__always)
    private mutating func flushCompleteBytes() {
        while bitCount >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: accumulator >> 56))
            accumulator <<= 8
            bitCount -= 8
        }
    }

    public mutating func finishBytes() -> [UInt8] {
        alignToByteWithZeros()
        return bytes
    }
}

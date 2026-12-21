import Foundation

/// Decoded RFC 9639 STREAMINFO metadata block.
public struct FLACStreamInfo: Sendable, Equatable {
    public let minBlockSize: Int
    public let maxBlockSize: Int
    public let minFrameSize: Int
    public let maxFrameSize: Int
    public let sampleRate: Int
    public let channelCount: Int
    public let bitsPerSample: Int
    public let totalSamples: UInt64
    public let md5: [UInt8]

    public var md5Hex: String {
        md5.map { String(format: "%02x", $0) }.joined()
    }

    public var hasMD5: Bool {
        md5.contains { $0 != 0 }
    }
}

/// A raw non-STREAMINFO FLAC metadata block (e.g. VORBIS_COMMENT, PICTURE, CUESHEET).
public struct FLACMetadataBlock: Sendable, Equatable {
    /// RFC 9639 metadata block type (1 = PADDING, 2 = APPLICATION, 3 = SEEKTABLE,
    /// 4 = VORBIS_COMMENT, 5 = CUESHEET, 6 = PICTURE).
    public let type: UInt8
    public let payload: [UInt8]

    public init(type: UInt8, payload: [UInt8]) {
        self.type = type
        self.payload = payload
    }

    /// True for metadata blocks that remain valid across lossless re-encoding
    /// (preserves tags, artwork, cuesheets, and application metadata; drops PADDING and stale SEEKTABLE).
    public var isPreservableOnReencode: Bool {
        type != 0 && type != 1 && type != 3 && type <= 6
    }
}

/// Detailed structural telemetry for a single decoded FLAC frame.
public struct FLACDecodedFrameInfo: Sendable, Equatable {
    public let frameIndex: Int
    public let startSample: Int
    public let blockSize: Int
    public let byteSize: Int
    public let isVariableBlockSize: Bool
    public let channelAssignment: String
    public let subframeTypes: [String]
    public let wastedBits: [Int]
}

/// Complete decoded FLAC stream, including PCM audio, metadata, and per-frame structure.
public struct FLACDecodedStream: Sendable {
    public let audio: AudioBuffer
    public let streamInfo: FLACStreamInfo
    public let metadataBlocks: [FLACMetadataBlock]
    public let frames: [FLACDecodedFrameInfo]
    public let md5Verified: Bool
}

public enum FLACDecodeError: Error, CustomStringConvertible, Equatable {
    case invalidMagic
    case truncatedStream(String)
    case invalidMetadata(String)
    case invalidFrameHeader(String)
    case crc8Mismatch(expected: UInt8, actual: UInt8, frameIndex: Int)
    case crc16Mismatch(expected: UInt16, actual: UInt16, frameIndex: Int)
    case invalidSubframe(String)
    case invalidResidual(String)
    case sampleOutOfRange(Int64, bitsPerSample: Int)
    case md5Mismatch(expected: String, actual: String)
    case sampleCountMismatch(expected: UInt64, actual: Int)

    public var description: String {
        switch self {
        case .invalidMagic:
            return "Invalid FLAC stream: missing 'fLaC' magic header"
        case .truncatedStream(let msg):
            return "Truncated FLAC stream: \(msg)"
        case .invalidMetadata(let msg):
            return "Invalid FLAC metadata: \(msg)"
        case .invalidFrameHeader(let msg):
            return "Invalid FLAC frame header: \(msg)"
        case .crc8Mismatch(let expected, let actual, let idx):
            return String(format: "Frame %d CRC-8 mismatch (expected 0x%02x, got 0x%02x)", idx, expected, actual)
        case .crc16Mismatch(let expected, let actual, let idx):
            return String(format: "Frame %d CRC-16 mismatch (expected 0x%04x, got 0x%04x)", idx, expected, actual)
        case .invalidSubframe(let msg):
            return "Invalid FLAC subframe: \(msg)"
        case .invalidResidual(let msg):
            return "Invalid FLAC residual block: \(msg)"
        case .sampleOutOfRange(let value, let bps):
            return "Decoded sample \(value) outside signed \(bps)-bit PCM range"
        case .md5Mismatch(let expected, let actual):
            return "FLAC MD5 checksum mismatch (expected \(expected), got \(actual))"
        case .sampleCountMismatch(let expected, let actual):
            return "Decoded sample count \(actual) does not match STREAMINFO totalSamples \(expected)"
        }
    }
}

/// Pure-Swift RFC 9639 lossless FLAC decoder with full CRC-8, CRC-16, and MD5 verification.
public enum FLACDecoder {
    public static func decode(url: URL, verifyMD5: Bool = true) throws -> FLACDecodedStream {
        let data = try Data(contentsOf: url)
        return try decode(data: data, verifyMD5: verifyMD5)
    }

    public static func decode(data: Data, verifyMD5: Bool = true) throws -> FLACDecodedStream {
        let bytes = [UInt8](data)
        return try bytes.withUnsafeBufferPointer { buf in
            try decode(buffer: buf, verifyMD5: verifyMD5)
        }
    }

    private static func decode(buffer: UnsafeBufferPointer<UInt8>, verifyMD5: Bool) throws -> FLACDecodedStream {
        var pos = 0
        let count = buffer.count

        // Optionally skip a prepended ID3v2 tag (commonly found on real-world tagged FLAC files).
        if count >= 10 && buffer[0] == 0x49 && buffer[1] == 0x44 && buffer[2] == 0x33 {
            let flags = buffer[5]
            let tagSize = (Int(buffer[6] & 0x7F) << 21)
                | (Int(buffer[7] & 0x7F) << 14)
                | (Int(buffer[8] & 0x7F) << 7)
                | Int(buffer[9] & 0x7F)
            let footerSize = (flags & 0x10) != 0 ? 10 : 0
            let nextPos = 10 + tagSize + footerSize
            guard nextPos <= count else {
                throw FLACDecodeError.truncatedStream("ID3v2 tag extends beyond EOF")
            }
            pos = nextPos
        }

        // Check "fLaC" magic.
        guard pos + 4 <= count,
              buffer[pos] == 0x66,
              buffer[pos + 1] == 0x4C,
              buffer[pos + 2] == 0x61,
              buffer[pos + 3] == 0x43
        else {
            throw FLACDecodeError.invalidMagic
        }
        pos += 4

        // Parse metadata blocks; STREAMINFO must come first.
        var streamInfo: FLACStreamInfo? = nil
        var metadataBlocks: [FLACMetadataBlock] = []
        var isLastMetadata = false

        while !isLastMetadata {
            guard pos + 4 <= count else {
                throw FLACDecodeError.truncatedStream("Metadata block header truncated")
            }
            let headerByte = buffer[pos]
            isLastMetadata = (headerByte & 0x80) != 0
            let blockType = headerByte & 0x7F
            let blockLen = (Int(buffer[pos + 1]) << 16)
                | (Int(buffer[pos + 2]) << 8)
                | Int(buffer[pos + 3])
            pos += 4

            guard blockType != 127 else {
                throw FLACDecodeError.invalidMetadata("Invalid metadata block type 127")
            }
            guard pos + blockLen <= count else {
                throw FLACDecodeError.truncatedStream("Metadata block type \(blockType) extends beyond EOF")
            }

            if streamInfo == nil {
                guard blockType == 0, blockLen == 34 else {
                    throw FLACDecodeError.invalidMetadata("First metadata block must be 34-byte STREAMINFO")
                }
                let minBS = (Int(buffer[pos]) << 8) | Int(buffer[pos + 1])
                let maxBS = (Int(buffer[pos + 2]) << 8) | Int(buffer[pos + 3])
                let minFS = (Int(buffer[pos + 4]) << 16) | (Int(buffer[pos + 5]) << 8) | Int(buffer[pos + 6])
                let maxFS = (Int(buffer[pos + 7]) << 16) | (Int(buffer[pos + 8]) << 8) | Int(buffer[pos + 9])

                let packed = (UInt64(buffer[pos + 10]) << 56)
                    | (UInt64(buffer[pos + 11]) << 48)
                    | (UInt64(buffer[pos + 12]) << 40)
                    | (UInt64(buffer[pos + 13]) << 32)
                    | (UInt64(buffer[pos + 14]) << 24)
                    | (UInt64(buffer[pos + 15]) << 16)
                    | (UInt64(buffer[pos + 16]) << 8)
                    | UInt64(buffer[pos + 17])

                let sampleRate = Int(packed >> 44)
                let channels = Int((packed >> 41) & 0x7) + 1
                let bps = Int((packed >> 36) & 0x1F) + 1
                let totalSamples = packed & 0xFFFFFFFFF

                guard minBS >= 16, maxBS >= minBS, maxBS <= 65535 else {
                    throw FLACDecodeError.invalidMetadata("Invalid block size bounds \(minBS)..\(maxBS)")
                }
                guard sampleRate >= 1 && sampleRate <= 0xFFFFF else {
                    throw FLACDecodeError.invalidMetadata("Invalid sample rate \(sampleRate)")
                }
                guard channels >= 1 && channels <= 8 else {
                    throw FLACDecodeError.invalidMetadata("Invalid channel count \(channels)")
                }
                guard bps >= 4 && bps <= 32 else {
                    throw FLACDecodeError.invalidMetadata("Invalid bits per sample \(bps)")
                }

                var md5 = [UInt8](repeating: 0, count: 16)
                for i in 0..<16 {
                    md5[i] = buffer[pos + 18 + i]
                }

                streamInfo = FLACStreamInfo(
                    minBlockSize: minBS,
                    maxBlockSize: maxBS,
                    minFrameSize: minFS,
                    maxFrameSize: maxFS,
                    sampleRate: sampleRate,
                    channelCount: channels,
                    bitsPerSample: bps,
                    totalSamples: totalSamples,
                    md5: md5
                )
            } else {
                guard blockType != 0 else {
                    throw FLACDecodeError.invalidMetadata("Duplicate STREAMINFO block")
                }
                let slice = UnsafeBufferPointer(rebasing: buffer[pos..<(pos + blockLen)])
                metadataBlocks.append(FLACMetadataBlock(type: blockType, payload: Array(slice)))
            }
            pos += blockLen
        }

        guard let info = streamInfo else {
            throw FLACDecodeError.invalidMetadata("Missing STREAMINFO block")
        }

        // Prepare planar PCM buffers.
        let chCount = info.channelCount
        let bps = info.bitsPerSample
        var channels = Array(repeating: [Int32](), count: chCount)
        if info.totalSamples > 0 && info.totalSamples <= 1_000_000_000 {
            let cap = Int(info.totalSamples)
            for ch in 0..<chCount {
                channels[ch].reserveCapacity(cap)
            }
        }

        var reader = BitReader(buffer: buffer, byteOffset: pos)
        var frames: [FLACDecodedFrameInfo] = []
        var frameIndex = 0
        var totalDecoded = 0

        // Scratch buffers reused across frames to minimize allocations.
        var subframeScratch = Array(repeating: [Int64](), count: chCount)
        let minSample: Int64 = (bps == 32) ? Int64(Int32.min) : -(Int64(1) << (bps - 1))
        let maxSample: Int64 = (bps == 32) ? Int64(Int32.max) : ((Int64(1) << (bps - 1)) - 1)

        while reader.bytesRemaining > 0 {
            let frameStartByte = reader.bytePosition

            // 1. Frame Header
            let syncAndStrategy = try reader.readBits(16)
            guard (syncAndStrategy & 0xFFFC) == 0xFFF8 else {
                throw FLACDecodeError.invalidFrameHeader(
                    String(format: "Bad frame sync 0x%04x at byte %d", syncAndStrategy, frameStartByte)
                )
            }
            guard (syncAndStrategy & 0x0002) == 0 else {
                throw FLACDecodeError.invalidFrameHeader("Reserved frame header bit is non-zero")
            }
            let isVariable = (syncAndStrategy & 0x0001) != 0

            let bsCode = Int(try reader.readBits(4))
            let srCode = Int(try reader.readBits(4))
            let chCode = Int(try reader.readBits(4))
            let bpsCode = Int(try reader.readBits(3))
            let reservedBit = try reader.readBits(1)
            guard reservedBit == 0 else {
                throw FLACDecodeError.invalidFrameHeader("Reserved header trailing bit is non-zero")
            }

            // UTF-8 coded frame or sample number (1..7 bytes).
            let _ = try reader.readUTF8(maxBytes: isVariable ? 7 : 6)

            // Decode block size.
            let blockSize: Int
            switch bsCode {
            case 1: blockSize = 192
            case 2...5: blockSize = 576 << (bsCode - 2)
            case 6: blockSize = Int(try reader.readByte()) + 1
            case 7:
                let hi = Int(try reader.readByte())
                let lo = Int(try reader.readByte())
                blockSize = ((hi << 8) | lo) + 1
            case 8...15: blockSize = 256 << (bsCode - 8)
            default:
                throw FLACDecodeError.invalidFrameHeader("Reserved block size code 0")
            }

            // Decode sample rate (validate against STREAMINFO).
            let frameSR: Int
            switch srCode {
            case 0: frameSR = info.sampleRate
            case 1: frameSR = 88200
            case 2: frameSR = 176400
            case 3: frameSR = 192000
            case 4: frameSR = 8000
            case 5: frameSR = 16000
            case 6: frameSR = 22050
            case 7: frameSR = 24000
            case 8: frameSR = 32000
            case 9: frameSR = 44100
            case 10: frameSR = 48000
            case 11: frameSR = 96000
            case 12: frameSR = Int(try reader.readByte()) * 1000
            case 13:
                let hi = Int(try reader.readByte())
                let lo = Int(try reader.readByte())
                frameSR = (hi << 8) | lo
            case 14:
                let hi = Int(try reader.readByte())
                let lo = Int(try reader.readByte())
                frameSR = ((hi << 8) | lo) * 10
            default:
                throw FLACDecodeError.invalidFrameHeader("Invalid sample rate code 15")
            }
            guard frameSR == info.sampleRate else {
                throw FLACDecodeError.invalidFrameHeader(
                    "Frame sample rate \(frameSR) disagrees with STREAMINFO \(info.sampleRate)"
                )
            }

            // Decode channel assignment.
            let frameChannels: Int
            let assignmentLabel: String
            switch chCode {
            case 0...7:
                frameChannels = chCode + 1
                assignmentLabel = "independent"
            case 8:
                frameChannels = 2
                assignmentLabel = "left-side"
            case 9:
                frameChannels = 2
                assignmentLabel = "right-side"
            case 10:
                frameChannels = 2
                assignmentLabel = "mid-side"
            default:
                throw FLACDecodeError.invalidFrameHeader("Reserved channel assignment \(chCode)")
            }
            guard frameChannels == chCount else {
                throw FLACDecodeError.invalidFrameHeader(
                    "Frame channel count \(frameChannels) disagrees with STREAMINFO \(chCount)"
                )
            }

            // Decode sample bit depth.
            let frameBPS: Int
            switch bpsCode {
            case 0: frameBPS = bps
            case 1: frameBPS = 8
            case 2: frameBPS = 12
            case 4: frameBPS = 16
            case 5: frameBPS = 20
            case 6: frameBPS = 24
            case 7: frameBPS = 32
            default:
                throw FLACDecodeError.invalidFrameHeader("Reserved bits-per-sample code \(bpsCode)")
            }
            guard frameBPS == bps else {
                throw FLACDecodeError.invalidFrameHeader(
                    "Frame bit depth \(frameBPS) disagrees with STREAMINFO \(bps)"
                )
            }

            // Verify CRC-8 over frame header bytes.
            let headerEndByte = reader.bytePosition
            let expectedCRC8 = try reader.readByte()
            let actualCRC8 = FLACCRC.crc8(UnsafeBufferPointer(rebasing: buffer[frameStartByte..<headerEndByte]))
            guard actualCRC8 == expectedCRC8 else {
                throw FLACDecodeError.crc8Mismatch(expected: expectedCRC8, actual: actualCRC8, frameIndex: frameIndex)
            }

            // 2. Decode Subframes
            var subframeTypes: [String] = []
            var subframeWasted: [Int] = []
            subframeTypes.reserveCapacity(chCount)
            subframeWasted.reserveCapacity(chCount)

            for ch in 0..<chCount {
                // Side channel carries 1 extra bit per RFC 9639 §9.1.
                let isSideChannel = (chCode == 8 && ch == 1)
                    || (chCode == 9 && ch == 0)
                    || (chCode == 10 && ch == 1)
                let subBPS = bps + (isSideChannel ? 1 : 0)

                if subframeScratch[ch].count < blockSize {
                    subframeScratch[ch] = [Int64](repeating: 0, count: blockSize)
                }
                let (typeLabel, wasted) = try decodeSubframe(
                    reader: &reader,
                    blockSize: blockSize,
                    subframeBPS: subBPS,
                    output: &subframeScratch[ch]
                )
                subframeTypes.append(typeLabel)
                subframeWasted.append(wasted)
            }

            // 3. Zero-padding to byte boundary + CRC-16 check
            try reader.alignToByteVerifyingZeroPad()
            let crc16Start = reader.bytePosition
            let hiCRC = UInt16(try reader.readByte())
            let loCRC = UInt16(try reader.readByte())
            let expectedCRC16 = (hiCRC << 8) | loCRC
            let actualCRC16 = FLACCRC.crc16(UnsafeBufferPointer(rebasing: buffer[frameStartByte..<crc16Start]))
            guard actualCRC16 == expectedCRC16 else {
                throw FLACDecodeError.crc16Mismatch(expected: expectedCRC16, actual: actualCRC16, frameIndex: frameIndex)
            }
            let frameEndByte = reader.bytePosition

            // 4. Undo stereo decorrelation and store verified Int32 samples
            switch chCode {
            case 8: // left-side: ch0 = L, ch1 = L - R => R = L - S
                for i in 0..<blockSize {
                    let l = subframeScratch[0][i]
                    let s = subframeScratch[1][i]
                    let r = l &- s
                    guard l >= minSample && l <= maxSample else {
                        throw FLACDecodeError.sampleOutOfRange(l, bitsPerSample: bps)
                    }
                    guard r >= minSample && r <= maxSample else {
                        throw FLACDecodeError.sampleOutOfRange(r, bitsPerSample: bps)
                    }
                    channels[0].append(Int32(l))
                    channels[1].append(Int32(r))
                }
            case 9: // right-side: ch0 = L - R, ch1 = R => L = R + S
                for i in 0..<blockSize {
                    let s = subframeScratch[0][i]
                    let r = subframeScratch[1][i]
                    let l = r &+ s
                    guard l >= minSample && l <= maxSample else {
                        throw FLACDecodeError.sampleOutOfRange(l, bitsPerSample: bps)
                    }
                    guard r >= minSample && r <= maxSample else {
                        throw FLACDecodeError.sampleOutOfRange(r, bitsPerSample: bps)
                    }
                    channels[0].append(Int32(l))
                    channels[1].append(Int32(r))
                }
            case 10: // mid-side: mid = (M << 1) | (S & 1); L = (mid + S) >> 1; R = (mid - S) >> 1
                for i in 0..<blockSize {
                    let m = subframeScratch[0][i]
                    let s = subframeScratch[1][i]
                    let mid = (m &<< 1) | (s & 1)
                    let l = (mid &+ s) >> 1
                    let r = (mid &- s) >> 1
                    guard l >= minSample && l <= maxSample else {
                        throw FLACDecodeError.sampleOutOfRange(l, bitsPerSample: bps)
                    }
                    guard r >= minSample && r <= maxSample else {
                        throw FLACDecodeError.sampleOutOfRange(r, bitsPerSample: bps)
                    }
                    channels[0].append(Int32(l))
                    channels[1].append(Int32(r))
                }
            default: // independent
                for ch in 0..<chCount {
                    for i in 0..<blockSize {
                        let v = subframeScratch[ch][i]
                        guard v >= minSample && v <= maxSample else {
                            throw FLACDecodeError.sampleOutOfRange(v, bitsPerSample: bps)
                        }
                        channels[ch].append(Int32(v))
                    }
                }
            }

            frames.append(FLACDecodedFrameInfo(
                frameIndex: frameIndex,
                startSample: totalDecoded,
                blockSize: blockSize,
                byteSize: frameEndByte - frameStartByte,
                isVariableBlockSize: isVariable,
                channelAssignment: assignmentLabel,
                subframeTypes: subframeTypes,
                wastedBits: subframeWasted
            ))
            totalDecoded += blockSize
            frameIndex += 1
        }

        if info.totalSamples != 0 && UInt64(totalDecoded) != info.totalSamples {
            throw FLACDecodeError.sampleCountMismatch(expected: info.totalSamples, actual: totalDecoded)
        }

        var md5Verified = false
        if info.hasMD5 {
            let actualMD5 = MD5.flacPCMDigest(channels: channels, bitsPerSample: bps, frameCount: totalDecoded)
            if actualMD5 == info.md5 {
                md5Verified = true
            } else if verifyMD5 {
                let actualHex = actualMD5.map { String(format: "%02x", $0) }.joined()
                throw FLACDecodeError.md5Mismatch(expected: info.md5Hex, actual: actualHex)
            }
        }

        let audio = AudioBuffer(sampleRate: info.sampleRate, bitsPerSample: bps, channels: channels)
        return FLACDecodedStream(
            audio: audio,
            streamInfo: info,
            metadataBlocks: metadataBlocks,
            frames: frames,
            md5Verified: md5Verified
        )
    }

    private static func decodeSubframe(
        reader: inout BitReader,
        blockSize: Int,
        subframeBPS: Int,
        output: inout [Int64]
    ) throws -> (typeLabel: String, wastedBits: Int) {
        let zeroPad = try reader.readBits(1)
        guard zeroPad == 0 else {
            throw FLACDecodeError.invalidSubframe("Subframe header zero pad bit is 1")
        }
        let typeCode = Int(try reader.readBits(6))
        let hasWasted = try reader.readBits(1)
        var wastedBits = 0
        if hasWasted == 1 {
            let k = try reader.readUnary()
            wastedBits = Int(k) + 1
            guard wastedBits < subframeBPS else {
                throw FLACDecodeError.invalidSubframe("Wasted bits \(wastedBits) >= subframe bit depth \(subframeBPS)")
            }
        }
        let effectiveBPS = subframeBPS - wastedBits

        let typeLabel: String
        if typeCode == 0 {
            // CONSTANT
            let value = try reader.readSigned(bits: effectiveBPS)
            for i in 0..<blockSize {
                output[i] = value
            }
            typeLabel = "constant"
        } else if typeCode == 1 {
            // VERBATIM
            for i in 0..<blockSize {
                output[i] = try reader.readSigned(bits: effectiveBPS)
            }
            typeLabel = "verbatim"
        } else if typeCode >= 8 && typeCode <= 12 {
            // FIXED
            let order = typeCode - 8
            guard order <= blockSize else {
                throw FLACDecodeError.invalidSubframe("Fixed order \(order) exceeds block size \(blockSize)")
            }
            for i in 0..<order {
                output[i] = try reader.readSigned(bits: effectiveBPS)
            }
            try decodeResiduals(reader: &reader, blockSize: blockSize, predictorOrder: order, into: &output)
            switch order {
            case 0:
                break
            case 1:
                for i in 1..<blockSize {
                    output[i] = output[i] &+ output[i - 1]
                }
            case 2:
                for i in 2..<blockSize {
                    output[i] = output[i] &+ (2 &* output[i - 1]) &- output[i - 2]
                }
            case 3:
                for i in 3..<blockSize {
                    output[i] = output[i] &+ (3 &* output[i - 1]) &- (3 &* output[i - 2]) &+ output[i - 3]
                }
            case 4:
                for i in 4..<blockSize {
                    output[i] = output[i] &+ (4 &* output[i - 1]) &- (6 &* output[i - 2]) &+ (4 &* output[i - 3]) &- output[i - 4]
                }
            default:
                break
            }
            typeLabel = "fixed(\(order))"
        } else if typeCode >= 32 && typeCode <= 63 {
            // LPC
            let order = typeCode - 31
            guard order <= blockSize else {
                throw FLACDecodeError.invalidSubframe("LPC order \(order) exceeds block size \(blockSize)")
            }
            for i in 0..<order {
                output[i] = try reader.readSigned(bits: effectiveBPS)
            }
            let precCode = Int(try reader.readBits(4))
            guard precCode != 15 else {
                throw FLACDecodeError.invalidSubframe("Reserved LPC coefficient precision 15")
            }
            let precision = precCode + 1
            let shift = Int(try reader.readSigned(bits: 5))
            guard shift >= 0 else {
                throw FLACDecodeError.invalidSubframe("Negative LPC shift \(shift) is forbidden")
            }
            var coeffs = [Int64](repeating: 0, count: order)
            for j in 0..<order {
                coeffs[j] = try reader.readSigned(bits: precision)
            }
            try decodeResiduals(reader: &reader, blockSize: blockSize, predictorOrder: order, into: &output)
            output.withUnsafeMutableBufferPointer { outBuf in
                coeffs.withUnsafeBufferPointer { cBuf in
                    let outPtr = outBuf.baseAddress!
                    let cPtr = cBuf.baseAddress!
                    for i in order..<blockSize {
                        var sum: Int64 = 0
                        for j in 0..<order {
                            sum &+= cPtr[j] &* outPtr[i - j - 1]
                        }
                        outPtr[i] = outPtr[i] &+ (sum >> shift)
                    }
                }
            }
            typeLabel = "lpc(\(order))"
        } else {
            throw FLACDecodeError.invalidSubframe("Reserved subframe type \(typeCode)")
        }

        if wastedBits > 0 {
            for i in 0..<blockSize {
                output[i] = output[i] &<< wastedBits
            }
        }
        return (typeLabel, wastedBits)
    }

    private static func decodeResiduals(
        reader: inout BitReader,
        blockSize: Int,
        predictorOrder: Int,
        into output: inout [Int64]
    ) throws {
        let method = Int(try reader.readBits(2))
        guard method == 0 || method == 1 else {
            throw FLACDecodeError.invalidResidual("Reserved residual coding method \(method)")
        }
        let paramBits = (method == 0) ? 4 : 5
        let escapeParam = (1 << paramBits) - 1

        let partitionOrder = Int(try reader.readBits(4))
        let numPartitions = 1 << partitionOrder
        guard blockSize % numPartitions == 0 else {
            throw FLACDecodeError.invalidResidual("Block size \(blockSize) not divisible by \(numPartitions) partitions")
        }
        let partSamples = blockSize >> partitionOrder
        if partitionOrder > 0 && partSamples <= predictorOrder {
            throw FLACDecodeError.invalidResidual("Partition size \(partSamples) <= predictor order \(predictorOrder)")
        }

        var sampleIndex = predictorOrder
        for p in 0..<numPartitions {
            let count = (p == 0) ? (partSamples - predictorOrder) : partSamples
            let param = Int(try reader.readBits(paramBits))
            if param == escapeParam {
                let rawBits = Int(try reader.readBits(5))
                if rawBits == 0 {
                    for _ in 0..<count {
                        output[sampleIndex] = 0
                        sampleIndex += 1
                    }
                } else {
                    for _ in 0..<count {
                        output[sampleIndex] = try reader.readSigned(bits: rawBits)
                        sampleIndex += 1
                    }
                }
            } else {
                for _ in 0..<count {
                    let q = try reader.readUnary()
                    let rem = (param > 0) ? try reader.readBits(param) : 0
                    let folded = (q << UInt64(param)) | rem
                    // Zigzag inverse: even u -> +(u/2), odd u -> -((u+1)/2)
                    let signed = Int64(bitPattern: (folded >> 1) ^ (0 &- (folded & 1)))
                    output[sampleIndex] = signed
                    sampleIndex += 1
                }
            }
        }
    }
}

/// Fast big-endian bit reader over an UnsafeBufferPointer<UInt8>.
private struct BitReader {
    let buffer: UnsafeBufferPointer<UInt8>
    private var byteIndex: Int
    private var accumulator: UInt64 = 0
    private var bitCount: Int = 0 // valid bits left-aligned at top of accumulator (0..64)

    init(buffer: UnsafeBufferPointer<UInt8>, byteOffset: Int) {
        self.buffer = buffer
        self.byteIndex = byteOffset
    }

    var bytePosition: Int {
        precondition((bitCount & 7) == 0, "Reader must be byte-aligned")
        return byteIndex - (bitCount >> 3)
    }

    var bytesRemaining: Int {
        (buffer.count - byteIndex) + (bitCount >> 3)
    }

    @inline(__always)
    private mutating func refill() {
        while bitCount <= 56 && byteIndex < buffer.count {
            accumulator |= UInt64(buffer[byteIndex]) << UInt64(56 - bitCount)
            byteIndex += 1
            bitCount += 8
        }
    }

    @inline(__always)
    mutating func readBits(_ count: Int) throws -> UInt64 {
        precondition(count >= 0 && count <= 64)
        if count == 0 { return 0 }
        if bitCount < count {
            refill()
            if bitCount < count {
                // Handle count > 56 where accumulator couldn't hold all bits at once.
                if count > 56 {
                    let hiCount = count - 32
                    let hi = try readBits(hiCount)
                    let lo = try readBits(32)
                    return (hi << 32) | lo
                }
                throw FLACDecodeError.truncatedStream("Unexpected EOF reading \(count) bits")
            }
        }
        let value = accumulator >> UInt64(64 - count)
        accumulator = (count == 64) ? 0 : (accumulator << UInt64(count))
        bitCount -= count
        return value
    }

    @inline(__always)
    mutating func readSigned(bits count: Int) throws -> Int64 {
        precondition(count >= 1 && count <= 64)
        let u = try readBits(count)
        if count == 64 {
            return Int64(bitPattern: u)
        }
        let shift = 64 - count
        return Int64(bitPattern: u << UInt64(shift)) >> shift
    }

    @inline(__always)
    mutating func readByte() throws -> UInt8 {
        UInt8(try readBits(8))
    }

    @inline(__always)
    mutating func readUnary() throws -> UInt64 {
        var q: UInt64 = 0
        while true {
            if bitCount == 0 {
                refill()
                if bitCount == 0 {
                    throw FLACDecodeError.truncatedStream("Unexpected EOF in unary code")
                }
            }
            if accumulator == 0 {
                q &+= UInt64(bitCount)
                bitCount = 0
                continue
            }
            let zeros = accumulator.leadingZeroBitCount
            if zeros < bitCount {
                q &+= UInt64(zeros)
                let consume = zeros + 1
                accumulator = (consume == 64) ? 0 : (accumulator << UInt64(consume))
                bitCount -= consume
                return q
            } else {
                q &+= UInt64(bitCount)
                accumulator = 0
                bitCount = 0
            }
        }
    }

    mutating func readUTF8(maxBytes: Int) throws -> UInt64 {
        let first = try readByte()
        if (first & 0x80) == 0 {
            return UInt64(first)
        }
        let leadingOnes = (~first).leadingZeroBitCount
        guard leadingOnes >= 2 && leadingOnes <= maxBytes else {
            throw FLACDecodeError.invalidFrameHeader(String(format: "Invalid UTF-8 frame number lead byte 0x%02x", first))
        }
        let mask: UInt8 = (leadingOnes >= 7) ? 0 : ((1 << (7 - leadingOnes)) - 1)
        var value = UInt64(first & mask)
        for _ in 1..<leadingOnes {
            let cont = try readByte()
            guard (cont & 0xC0) == 0x80 else {
                throw FLACDecodeError.invalidFrameHeader(String(format: "Invalid UTF-8 continuation byte 0x%02x", cont))
            }
            value = (value << 6) | UInt64(cont & 0x3F)
        }
        return value
    }

    mutating func alignToByteVerifyingZeroPad() throws {
        let rem = bitCount & 7
        if rem != 0 {
            let pad = try readBits(rem)
            guard pad == 0 else {
                throw FLACDecodeError.invalidSubframe("Non-zero frame alignment padding bits (\(pad))")
            }
        }
    }
}

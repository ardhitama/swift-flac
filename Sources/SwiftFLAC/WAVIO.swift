import Foundation

public struct AudioBuffer: Sendable {
    public let sampleRate: Int
    public let bitsPerSample: Int
    public let channels: [[Int32]]

    public var channelCount: Int { channels.count }
    public var frameCount: Int { channels.first?.count ?? 0 }

    public init(sampleRate: Int, bitsPerSample: Int, channels: [[Int32]]) {
        precondition((1...0xFFFFF).contains(sampleRate), "Sample rate must fit FLAC STREAMINFO")
        precondition(!channels.isEmpty && channels.count <= 8, "FLAC supports 1..8 channels")
        precondition(bitsPerSample >= 4 && bitsPerSample <= 32, "FLAC supports 4..32 bps")
        let count = channels[0].count
        precondition(channels.allSatisfy { $0.count == count }, "All channels must have equal length")
        precondition(count <= 0xFFFFFFFFF, "Sample count must fit FLAC STREAMINFO")
        if bitsPerSample < 32 {
            let bound = Int32(1) << (bitsPerSample - 1)
            precondition(channels.allSatisfy { $0.allSatisfy { $0 >= -bound && $0 < bound } },
                         "PCM values must fit the declared bit depth")
        }
        self.sampleRate = sampleRate
        self.bitsPerSample = bitsPerSample
        self.channels = channels
    }
}

public enum WAVError: Error, CustomStringConvertible {
    case invalidHeader(String)
    case unsupportedFormat(String)

    public var description: String {
        switch self {
        case .invalidHeader(let msg): return "Invalid WAV header: \(msg)"
        case .unsupportedFormat(let msg): return "Unsupported WAV format: \(msg)"
        }
    }
}

public enum WAVReader {
    public static func read(url: URL) throws -> AudioBuffer {
        let data = try Data(contentsOf: url)
        return try read(data: data)
    }

    public static func read(data: Data) throws -> AudioBuffer {
        let bytes = [UInt8](data)
        guard bytes.count >= 12,
              ascii(bytes, 0, 4) == "RIFF",
              ascii(bytes, 8, 4) == "WAVE"
        else {
            throw WAVError.invalidHeader("Expected RIFF/WAVE header")
        }

        var offset = 12
        var sampleRate = 0
        var numChannels = 0
        var bitsPerSample = 0
        var validBitsPerSample = 0
        var blockAlign = 0
        var foundFmt = false
        var dataStart = 0
        var dataLength = 0
        var foundData = false

        while offset + 8 <= bytes.count {
            let chunkID = ascii(bytes, offset, 4)
            let chunkSize = Int(readU32LE(bytes, offset + 4))
            let payloadStart = offset + 8
            guard payloadStart + chunkSize <= bytes.count else {
                throw WAVError.invalidHeader("Chunk '\(chunkID)' extends beyond EOF")
            }

            if chunkID == "fmt " {
                guard !foundFmt else { throw WAVError.invalidHeader("Multiple fmt chunks") }
                guard chunkSize >= 16 else {
                    throw WAVError.invalidHeader("fmt chunk too short (\(chunkSize) bytes)")
                }
                let audioFormat = readU16LE(bytes, payloadStart)
                numChannels = Int(readU16LE(bytes, payloadStart + 2))
                sampleRate = Int(readU32LE(bytes, payloadStart + 4))
                blockAlign = Int(readU16LE(bytes, payloadStart + 12))
                bitsPerSample = Int(readU16LE(bytes, payloadStart + 14))
                validBitsPerSample = bitsPerSample

                if audioFormat == 0xFFFE {
                    // WAVE_FORMAT_EXTENSIBLE: check SubFormat GUID starts with KSDATAFORMAT_SUBTYPE_PCM (1).
                    guard chunkSize >= 40 else {
                        throw WAVError.invalidHeader("Extensible fmt chunk too short")
                    }
                    let valid = Int(readU16LE(bytes, payloadStart + 18))
                    if valid > 0 {
                        validBitsPerSample = valid
                    }
                    let subFormat = Array(bytes[(payloadStart + 24)..<(payloadStart + 40)])
                    let pcmGUID: [UInt8] = [
                        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
                        0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
                    ]
                    guard subFormat == pcmGUID else {
                        throw WAVError.unsupportedFormat("Non-PCM WAVE_FORMAT_EXTENSIBLE subformat")
                    }
                } else if audioFormat != 1 {
                    throw WAVError.unsupportedFormat("Only uncompressed integer PCM is supported (got format \(audioFormat))")
                }

                guard (1...0xFFFFF).contains(sampleRate) else {
                    throw WAVError.unsupportedFormat("Sample rate must be 1...1048575 Hz")
                }
                guard numChannels >= 1 && numChannels <= 8 else {
                    throw WAVError.unsupportedFormat("Unsupported channel count \(numChannels) (FLAC supports 1..8)")
                }
                guard [8, 16, 24, 32].contains(bitsPerSample) else {
                    throw WAVError.unsupportedFormat("Unsupported container bit depth \(bitsPerSample)")
                }
                guard validBitsPerSample == bitsPerSample else {
                    throw WAVError.unsupportedFormat("Padded validBitsPerSample (\(validBitsPerSample) in \(bitsPerSample)) not yet supported")
                }
                let expectedAlign = numChannels * (bitsPerSample / 8)
                guard blockAlign == expectedAlign else {
                    throw WAVError.invalidHeader("Unexpected blockAlign \(blockAlign), expected \(expectedAlign)")
                }
                foundFmt = true
            } else if chunkID == "data" {
                guard !foundData else { throw WAVError.unsupportedFormat("Multiple data chunks") }
                dataStart = payloadStart
                dataLength = chunkSize
                foundData = true
            }

            offset = payloadStart + chunkSize + (chunkSize & 1)
        }

        guard foundFmt, foundData else {
            throw WAVError.invalidHeader("Missing fmt or data chunk")
        }
        guard dataLength % blockAlign == 0 else {
            throw WAVError.invalidHeader("Data chunk size not divisible by blockAlign")
        }

        let frameCount = dataLength / blockAlign
        var channels = Array(repeating: [Int32](repeating: 0, count: frameCount), count: numChannels)
        var pos = dataStart

        switch bitsPerSample {
        case 8:
            for i in 0..<frameCount {
                for ch in 0..<numChannels {
                    // WAV 8-bit PCM is unsigned (0..255); FLAC stores signed (-128..127).
                    channels[ch][i] = Int32(bytes[pos]) - 128
                    pos += 1
                }
            }
        case 16:
            for i in 0..<frameCount {
                for ch in 0..<numChannels {
                    let lo = UInt16(bytes[pos])
                    let hi = UInt16(bytes[pos + 1]) << 8
                    channels[ch][i] = Int32(Int16(bitPattern: lo | hi))
                    pos += 2
                }
            }
        case 24:
            for i in 0..<frameCount {
                for ch in 0..<numChannels {
                    let b0 = Int32(bytes[pos])
                    let b1 = Int32(bytes[pos + 1]) << 8
                    let b2 = Int32(Int8(bitPattern: bytes[pos + 2])) << 16
                    channels[ch][i] = b0 | b1 | b2
                    pos += 3
                }
            }
        case 32:
            for i in 0..<frameCount {
                for ch in 0..<numChannels {
                    let u = readU32LE(bytes, pos)
                    channels[ch][i] = Int32(bitPattern: u)
                    pos += 4
                }
            }
        default:
            throw WAVError.unsupportedFormat("Unsupported bit depth \(bitsPerSample)")
        }

        return AudioBuffer(sampleRate: sampleRate, bitsPerSample: bitsPerSample, channels: channels)
    }

    private static func ascii(_ bytes: [UInt8], _ start: Int, _ count: Int) -> String {
        String(bytes: bytes[start..<(start + count)], encoding: .ascii) ?? ""
    }

    private static func readU16LE(_ bytes: [UInt8], _ pos: Int) -> UInt16 {
        UInt16(bytes[pos]) | (UInt16(bytes[pos + 1]) << 8)
    }

    private static func readU32LE(_ bytes: [UInt8], _ pos: Int) -> UInt32 {
        UInt32(bytes[pos])
            | (UInt32(bytes[pos + 1]) << 8)
            | (UInt32(bytes[pos + 2]) << 16)
            | (UInt32(bytes[pos + 3]) << 24)
    }
}

import Foundation
#if canImport(AudioToolbox)
import AudioToolbox
#endif

/// Input audio container kind detected when reading an audio file for encoding.
public enum AudioInputFormat: Sendable, Equatable {
    case wav
    case flac
    case coreAudio(String)

    public var displayName: String {
        switch self {
        case .wav: return "WAV"
        case .flac: return "FLAC"
        case .coreAudio(let ext): return ext.uppercased()
        }
    }
}

/// Loaded PCM audio together with source container metadata.
public struct LoadedAudio: Sendable {
    public let audio: AudioBuffer
    public let sourceFormat: AudioInputFormat
    public let sourceFileSize: Int
    public let sourceStreamInfo: FLACStreamInfo?
    public let sourceMetadataBlocks: [FLACMetadataBlock]

    public init(
        audio: AudioBuffer,
        sourceFormat: AudioInputFormat,
        sourceFileSize: Int,
        sourceStreamInfo: FLACStreamInfo? = nil,
        sourceMetadataBlocks: [FLACMetadataBlock] = []
    ) {
        self.audio = audio
        self.sourceFormat = sourceFormat
        self.sourceFileSize = sourceFileSize
        self.sourceStreamInfo = sourceStreamInfo
        self.sourceMetadataBlocks = sourceMetadataBlocks
    }
}

public enum AudioInputError: Error, CustomStringConvertible {
    case unsupportedFormat(String)
    case readFailed(String)

    public var description: String {
        switch self {
        case .unsupportedFormat(let msg): return "Unsupported audio format: \(msg)"
        case .readFailed(let msg): return "Audio read failed: \(msg)"
        }
    }
}

/// Unified lossless audio reader supporting WAV, FLAC (for FLAC-to-FLAC re-encoding),
/// and Core Audio containers (AIFF, CAF, ALAC/M4A, etc.) on Apple platforms.
public enum AudioInputReader {
    public static func read(url: URL, verifyFLACMD5: Bool = true) throws -> LoadedAudio {
        let data = try Data(contentsOf: url)
        if looksLikeFLAC(data) {
            let decoded = try FLACDecoder.decode(data: data, verifyMD5: verifyFLACMD5)
            return LoadedAudio(
                audio: decoded.audio,
                sourceFormat: .flac,
                sourceFileSize: data.count,
                sourceStreamInfo: decoded.streamInfo,
                sourceMetadataBlocks: decoded.metadataBlocks
            )
        }
        if looksLikeWAV(data) {
            let audio = try WAVReader.read(data: data)
            return LoadedAudio(
                audio: audio,
                sourceFormat: .wav,
                sourceFileSize: data.count
            )
        }
        #if canImport(AudioToolbox)
        let audio = try readWithAudioToolbox(url: url)
        let ext = url.pathExtension.isEmpty ? "AUDIO" : url.pathExtension.lowercased()
        return LoadedAudio(
            audio: audio,
            sourceFormat: .coreAudio(ext),
            sourceFileSize: data.count
        )
        #else
        throw AudioInputError.unsupportedFormat("Expected WAV or FLAC file (got '\(url.lastPathComponent)')")
        #endif
    }

    public static func looksLikeFLAC(_ data: Data) -> Bool {
        if data.count >= 4,
           data[data.startIndex] == 0x66,
           data[data.startIndex + 1] == 0x4C,
           data[data.startIndex + 2] == 0x61,
           data[data.startIndex + 3] == 0x43
        {
            return true
        }
        // Check for ID3v2 header followed by fLaC magic.
        if data.count >= 14,
           data[data.startIndex] == 0x49,
           data[data.startIndex + 1] == 0x44,
           data[data.startIndex + 2] == 0x33
        {
            let base = data.startIndex
            let flags = data[base + 5]
            let tagSize = (Int(data[base + 6] & 0x7F) << 21)
                | (Int(data[base + 7] & 0x7F) << 14)
                | (Int(data[base + 8] & 0x7F) << 7)
                | Int(data[base + 9] & 0x7F)
            let footer = (flags & 0x10) != 0 ? 10 : 0
            let next = 10 + tagSize + footer
            if next + 4 <= data.count,
               data[base + next] == 0x66,
               data[base + next + 1] == 0x4C,
               data[base + next + 2] == 0x61,
               data[base + next + 3] == 0x43
            {
                return true
            }
        }
        return false
    }

    public static func looksLikeWAV(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let b = data.startIndex
        return data[b] == 0x52 && data[b + 1] == 0x49 && data[b + 2] == 0x46 && data[b + 3] == 0x46
            && data[b + 8] == 0x57 && data[b + 9] == 0x41 && data[b + 10] == 0x56 && data[b + 11] == 0x45
    }

    #if canImport(AudioToolbox)
    /// Reads AIFF, AIFC, CAF, ALAC/M4A, or other Core Audio files into exact integer PCM.
    private static func readWithAudioToolbox(url: URL) throws -> AudioBuffer {
        var extFile: ExtAudioFileRef?
        let openStatus = ExtAudioFileOpenURL(url as CFURL, &extFile)
        guard openStatus == noErr, let fileRef = extFile else {
            throw AudioInputError.unsupportedFormat("Core Audio couldn't open '\(url.lastPathComponent)' (status \(openStatus))")
        }
        defer { ExtAudioFileDispose(fileRef) }

        var fileASBD = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let getFmtStatus = ExtAudioFileGetProperty(
            fileRef,
            kExtAudioFileProperty_FileDataFormat,
            &propSize,
            &fileASBD
        )
        guard getFmtStatus == noErr else {
            throw AudioInputError.readFailed("Could not inspect audio format (status \(getFmtStatus))")
        }

        let sampleRate = Int(fileASBD.mSampleRate.rounded())
        let channelCount = Int(fileASBD.mChannelsPerFrame)
        guard (1...0xFFFFF).contains(sampleRate) else {
            throw AudioInputError.unsupportedFormat("Sample rate \(sampleRate) Hz outside FLAC range")
        }
        guard (1...8).contains(channelCount) else {
            throw AudioInputError.unsupportedFormat("Channel count \(channelCount) outside FLAC 1..8 range")
        }

        // Preserve integer source bit depth when known (PCM / ALAC); otherwise use 24-bit integer PCM.
        let sourceBits = Int(fileASBD.mBitsPerChannel)
        let targetBPS: Int
        if fileASBD.mFormatID == kAudioFormatLinearPCM {
            let isFloat = (fileASBD.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            if !isFloat && [8, 16, 24, 32].contains(sourceBits) {
                targetBPS = sourceBits
            } else {
                targetBPS = 24
            }
        } else if fileASBD.mFormatID == kAudioFormatAppleLossless {
            switch fileASBD.mFormatFlags {
            case 1: targetBPS = 16
            case 2: targetBPS = 20
            case 3: targetBPS = 24
            case 4: targetBPS = 32
            default: targetBPS = 24
            }
        } else {
            targetBPS = 24
        }

        // Decode into interleaved signed 32-bit integer PCM (aligned high when targetBPS < 32),
        // then arithmetic right-shift by (32 - targetBPS) to exact signed targetBPS integers.
        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channelCount),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channelCount),
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let setFmtStatus = ExtAudioFileSetProperty(
            fileRef,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        guard setFmtStatus == noErr else {
            throw AudioInputError.readFailed("Could not configure Core Audio PCM decoder (status \(setFmtStatus))")
        }

        var estFrames: Int64 = 0
        var lenPropSize = UInt32(MemoryLayout<Int64>.size)
        _ = ExtAudioFileGetProperty(fileRef, kExtAudioFileProperty_FileLengthFrames, &lenPropSize, &estFrames)

        var channels = Array(repeating: [Int32](), count: channelCount)
        if estFrames > 0 && estFrames < 500_000_000 {
            for ch in 0..<channelCount {
                channels[ch].reserveCapacity(Int(estFrames))
            }
        }

        let chunkFrames = 8192
        var interleaved = [Int32](repeating: 0, count: chunkFrames * channelCount)
        let rightShift = 32 - targetBPS

        while true {
            var frameCount = UInt32(chunkFrames)
            let status: OSStatus = interleaved.withUnsafeMutableBytes { rawBuf in
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioToolbox.AudioBuffer(
                        mNumberChannels: UInt32(channelCount),
                        mDataByteSize: UInt32(rawBuf.count),
                        mData: rawBuf.baseAddress
                    )
                )
                return ExtAudioFileRead(fileRef, &frameCount, &bufferList)
            }
            guard status == noErr else {
                throw AudioInputError.readFailed("Core Audio read failed (status \(status))")
            }
            if frameCount == 0 {
                break
            }
            let n = Int(frameCount)
            if rightShift == 0 {
                for i in 0..<n {
                    let base = i * channelCount
                    for ch in 0..<channelCount {
                        channels[ch].append(interleaved[base + ch])
                    }
                }
            } else {
                for i in 0..<n {
                    let base = i * channelCount
                    for ch in 0..<channelCount {
                        channels[ch].append(interleaved[base + ch] >> rightShift)
                    }
                }
            }
        }

        return AudioBuffer(sampleRate: sampleRate, bitsPerSample: targetBPS, channels: channels)
    }
    #endif
}

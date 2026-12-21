import Foundation
import SwiftFLAC

func printUsage() {
    let text = """
    Usage: swift-flac <input.(wav|flac|aiff|caf|m4a)> <output.flac> [options]

    Strictly lossless RFC 9639 FLAC encoder in Swift with hardware acceleration
    (Accelerate/AMX, SIMD, Metal) and differentiable/ML LPC optimization.
    Supports WAV -> FLAC, FLAC -> FLAC re-compression, and Apple Core Audio inputs.
    Defaults to maximum compression (--profile ultra).

    Options:
      --profile <fast|balanced|max|ultra>  Compression effort (default: ultra)
      --subset                             Use the streamable subset for wider playback support
      --fixed-blocksize <n>                Force a block size of 16..65535 (subset limits apply)
      --no-variable-blocksize              Compare fixed block sizes only
      --max-lpc-order <0..32>              Override max LPC order
      --max-partition-order <0..15>        Override max Rice partition order
      --accel <auto|cpu|accelerate|metal>  Hardware acceleration backend (default: auto)
      --ml-mode <auto|off|optimize>        Differentiable/ML optimization mode (default: auto)
      --ml-model <path>                    Optional CoreML (.mlmodelc/.mlpackage) advisor model
      --keep-metadata                      Preserve non-padding metadata blocks on FLAC -> FLAC
      --verify                             Decode the output with SwiftFLAC and verify bit-exact PCM & MD5
      --stats                              Print encoding statistics and hardware info to stderr
      -h, --help                           Show this help message
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args.contains("-h") || args.contains("--help") {
    printUsage()
    exit(args.isEmpty ? 1 : 0)
}

var positional: [String] = []
var profile: CompressionProfile = .ultra
var subset = false
var fixedBlockSize: Int? = nil
var useVariableBlockSize = true
var maxLPCOrder: Int? = nil
var maxPartitionOrder: Int? = nil
var accelMode: AccelerationMode = .auto
var mlMode: MLOptimizationMode = .auto
var mlModelPath: String? = nil
var keepMetadata = false
var verifyOutput = false
var showStats = false

var i = 0
while i < args.count {
    let arg = args[i]
    switch arg {
    case "--profile":
        guard i + 1 < args.count, let p = CompressionProfile(rawValue: args[i + 1]) else {
            FileHandle.standardError.write(Data("Invalid --profile value (expected fast|balanced|max|ultra)\n".utf8))
            exit(1)
        }
        profile = p
        i += 2
    case "--subset":
        subset = true
        i += 1
    case "--fixed-blocksize":
        guard i + 1 < args.count, let n = Int(args[i + 1]), n >= 16, n <= 65535 else {
            FileHandle.standardError.write(Data("Invalid --fixed-blocksize value (expected 16..65535)\n".utf8))
            exit(1)
        }
        fixedBlockSize = n
        useVariableBlockSize = false
        i += 2
    case "--no-variable-blocksize":
        useVariableBlockSize = false
        i += 1
    case "--max-lpc-order":
        guard i + 1 < args.count, let n = Int(args[i + 1]), n >= 0, n <= 32 else {
            FileHandle.standardError.write(Data("Invalid --max-lpc-order value (expected 0..32)\n".utf8))
            exit(1)
        }
        maxLPCOrder = n
        i += 2
    case "--max-partition-order":
        guard i + 1 < args.count, let n = Int(args[i + 1]), n >= 0, n <= 15 else {
            FileHandle.standardError.write(Data("Invalid --max-partition-order value (expected 0..15)\n".utf8))
            exit(1)
        }
        maxPartitionOrder = n
        i += 2
    case "--accel":
        guard i + 1 < args.count, let a = AccelerationMode(rawValue: args[i + 1]) else {
            FileHandle.standardError.write(Data("Invalid --accel value (expected auto|cpu|accelerate|metal)\n".utf8))
            exit(1)
        }
        accelMode = a
        i += 2
    case "--ml-mode":
        guard i + 1 < args.count, let m = MLOptimizationMode(rawValue: args[i + 1]) else {
            FileHandle.standardError.write(Data("Invalid --ml-mode value (expected auto|off|optimize)\n".utf8))
            exit(1)
        }
        mlMode = m
        i += 2
    case "--ml-model":
        guard i + 1 < args.count else {
            FileHandle.standardError.write(Data("Missing path for --ml-model\n".utf8))
            exit(1)
        }
        mlModelPath = args[i + 1]
        i += 2
    case "--keep-metadata":
        keepMetadata = true
        i += 1
    case "--verify":
        verifyOutput = true
        i += 1
    case "--stats":
        showStats = true
        i += 1
    default:
        if arg.hasPrefix("-") {
            FileHandle.standardError.write(Data("Unknown option: \(arg)\n".utf8))
            exit(1)
        }
        positional.append(arg)
        i += 1
    }
}

guard positional.count == 2 else {
    printUsage()
    exit(1)
}

let inputURL = URL(fileURLWithPath: positional[0])
let outputURL = URL(fileURLWithPath: positional[1])

do {
    let startTime = Date()
    let loaded = try AudioInputReader.read(url: inputURL)
    let audio = loaded.audio

    var advisor: (any MLAdvisor)? = nil
    if let path = mlModelPath {
        #if canImport(CoreML)
        advisor = try CoreMLAdvisor(modelURL: URL(fileURLWithPath: path))
        #else
        throw WAVError.unsupportedFormat("--ml-model requires CoreML on Apple platforms")
        #endif
    }

    let config = EncoderConfig(
        profile: profile,
        subset: subset,
        maxLPCOrder: maxLPCOrder,
        maxPartitionOrder: maxPartitionOrder,
        allowEscapeCoding: true,
        useVariableBlockSize: useVariableBlockSize,
        fixedBlockSize: fixedBlockSize,
        acceleration: accelMode,
        mlMode: mlMode,
        mlAdvisor: advisor
    )
    guard config.supports(sampleRate: audio.sampleRate, bitsPerSample: audio.bitsPerSample) else {
        throw WAVError.unsupportedFormat("Sample rate or bit depth cannot be represented in subset frame headers")
    }
    if let size = fixedBlockSize, !(config.minimumBlockSize...config.blockSizeLimit(sampleRate: audio.sampleRate)).contains(size) {
        throw WAVError.unsupportedFormat("Choose a subset block size in \(config.minimumBlockSize)...\(config.blockSizeLimit(sampleRate: audio.sampleRate))")
    }

    let metadataToPreserve = keepMetadata ? loaded.sourceMetadataBlocks : []
    let showLiveProgress = isatty(STDERR_FILENO) != 0 && audio.frameCount > 500_000
    var progressHandler: (@Sendable (EncodeProgress) -> Void)? = nil
    if showLiveProgress {
        progressHandler = { (p: EncodeProgress) in
            let pct = Int((p.fraction * 100.0).rounded())
            let line = "\r\u{1B}[Kswift-flac: \(p.stage) \(pct)%"
            FileHandle.standardError.write(Data(line.utf8))
        }
    }
    let (encoded, stats) = try FLACEncoder.encode(
        audio: audio,
        config: config,
        metadataBlocks: metadataToPreserve,
        progress: progressHandler,
        shouldCancel: nil
    )
    if showLiveProgress {
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
    }

    if verifyOutput {
        let decoded = try FLACDecoder.decode(data: encoded, verifyMD5: true)
        guard decoded.audio.sampleRate == audio.sampleRate,
              decoded.audio.bitsPerSample == audio.bitsPerSample,
              decoded.audio.channelCount == audio.channelCount,
              decoded.audio.channels == audio.channels
        else {
            throw FLACDecodeError.md5Mismatch(expected: "source PCM", actual: "decoded PCM mismatch")
        }
    }

    try encoded.write(to: outputURL, options: .atomic)
    let elapsed = Date().timeIntervalSince(startTime)

    if showStats {
        let ratio = stats.inputBytes > 0 ? Double(stats.outputBytes) / Double(stats.inputBytes) * 100.0 : 0.0
        var sourceNote = ""
        if loaded.sourceFormat == .flac && loaded.sourceFileSize > 0 {
            let delta = stats.outputBytes - loaded.sourceFileSize
            let pct = Double(delta) / Double(loaded.sourceFileSize) * 100.0
            sourceNote = String(format: ", FLAC->FLAC %+d B (%+.2f%% vs %d B source)", delta, pct, loaded.sourceFileSize)
        }
        let msg = String(
            format: "Encoded %d samples (%@, %d ch, %d Hz, %d-bit) -> %d bytes (%.2f%% of PCM%@, %d frames, blocksize %d..%d, variable=%@, %.2fs)\n",
            audio.frameCount,
            loaded.sourceFormat.displayName,
            audio.channelCount,
            audio.sampleRate,
            audio.bitsPerSample,
            stats.outputBytes,
            ratio,
            sourceNote,
            stats.frameCount,
            stats.minBlockSize,
            stats.maxBlockSize,
            stats.usedVariableBlockSize ? "yes" : "no",
            elapsed
        )
        FileHandle.standardError.write(Data(msg.utf8))
        let assignSummary = stats.channelAssignmentCounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        if !assignSummary.isEmpty {
            FileHandle.standardError.write(Data("  channels: \(assignSummary)\n".utf8))
        }
        #if canImport(Metal)
        if HardwareAccel.usesMetal(accelMode) {
            let dispatches = MetalQLPEvaluator.shared?.dispatchCount ?? 0
            FileHandle.standardError.write(Data("  Metal batches: \(dispatches)\n".utf8))
        }
        #endif
        let verifyLabel = verifyOutput ? " verified=bit-exact" : ""
        FileHandle.standardError.write(Data("  backend: profile=\(profile.rawValue) accel=\(accelMode.rawValue) ml=\(mlMode.rawValue)\(verifyLabel) hw=[\(HardwareCapabilities.current)]\n".utf8))
    }
} catch {
    FileHandle.standardError.write(Data("Error: \(error)\n".utf8))
    exit(1)
}

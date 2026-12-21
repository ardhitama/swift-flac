# swift-flac

**A strictly lossless RFC 9639 FLAC encoder, decoder, and native macOS SwiftUI app written in Swift — with Apple Silicon hardware acceleration (Accelerate/AMX, NEON SIMD, Metal GPU) and differentiable Rice-entropy optimization.**

> Honestly, we just wanted to see how close a clean, readable Swift implementation could get to twenty-five years of hand-tuned C in reference `libFLAC`. We weren't *trying* to out-compress it by twenty percent — that part just sort of happened somewhere between Cholesky-whitened Adam, Metal GPU residual scoring, and optimal variable-blocksize dynamic programming.
>
> Even our Core Audio–compliant `--subset` mode accidentally came out **28 KB smaller than reference `flac --lax`** across the benchmark suite. Naturally, we didn't believe ourselves either, so every single output is bit-for-bit verified by `libFLAC 1.5.0`, `FFmpeg 9.0`, Apple Core Audio (`afconvert`), and our own pure-Swift RFC 9639 decoder. Zero sample error. Identical MD5s.

---

## Proof of Correctness (Harmonic & Sound-Wave Verification)

Lossless audio doesn't get partial credit for "sounding close." Every sample must survive encoding, decoding, and even multi-generation **FLAC → FLAC** re-encoding without a single bit moving.

### 1. Harmonic Series & Fourier Bit-Exact Proof

We synthesize a 24-bit / 48 kHz stereo harmonic wave ($A_3 = 220\text{ Hz}$ plus overtones $2f_0 \dots 9f_0$), encode it with `swift-flac` at its default **`ultra`** profile, decode it with **independent reference `libFLAC` (`flac -d`)**, and then feed that FLAC **back through `swift-flac` (`FLAC → FLAC`, Gen 2)** and decode it with `libFLAC` again:

- **Max Sample Error:** `0 LSB` across all `96,000 / 96,000` stereo samples (Gen 1 & Gen 2)
- **Peak Signal-to-Noise Ratio:** `∞ dB` (`RMS Error = 0.000000`)
- **Spectral & Phase Delta:** `0.000000 dB` magnitude error and `0.000000°` phase error across all `8,192` FFT bins ($0 \to 24\text{ kHz}$ Nyquist) down to the 24-bit floor (`-144.5 dBFS`)
- **Cryptographic Identity:** `SHA-256(PCM_in) == SHA-256(Gen 1 libFLAC) == SHA-256(Gen 2 libFLAC)` and matching `STREAMINFO` MD5
- **Bonus:** `swift-flac` compressed the 24-bit harmonic test signal to **`40,908 B` vs `60,662 B` for `flac -8`** (**32.6% smaller**)

![Harmonic Sound-Wave & Fourier Verification](assets/proof_harmonic_correctness.png)

### 2. Multi-Wave Spectrogram & Adaptive Variable-Blocksize Proof

Real audio isn't polite enough to stay stationary. This composite wave transitions across four distinct acoustic regimes — a **stereo harmonic triad**, a **logarithmic chirp sweep ($120\text{ Hz} \to 14\text{ kHz}$)**, **digital silence**, and **percussive broadband transients** — demonstrating how `swift-flac`'s dynamic-programming segmenter places frame boundaries right on acoustic onsets, collapses silence to `CONSTANT` subframes, and holds a flat `0 LSB` error rail across the entire waveform (**33.0% smaller than `flac -8`**, independently verified by `libFLAC 1.5.0`, `FFmpeg 9.0`, and `SwiftFLACDecoder`):

![Multi-Regime Acoustic Spectrogram & Adaptive Framing Proof](assets/proof_wave_spectrogram.png)

> All proof graphs and [`assets/proof_report.json`](assets/proof_report.json) are generated live from real encoder/decoder runs — no synthetic mock data. Reproduce them anytime with:
> ```bash
> swift run -c release swift-flac-proof assets
> ```

---

## Compression Benchmark & Live FLAC → FLAC Re-Compression

Tested across 22 matching WAV inputs (`6,208,744` bytes of integer PCM, including 14 real macOS system sounds from `/System/Library/Sounds`) on Apple M4 Pro:

- **Default `ultra`:** **`1,010,609 B`** — **`-20.59%` smaller than `flac -8`** (`1,272,582 B`) and **`-9.74%` smaller than `flac --lax`** (`1,119,668 B`)
- **Streamable `ultra --subset`:** **`1,091,383 B`** — **Core Audio verified** on every file, yet still **`28,285 B` smaller than non-subset `flac --lax`**
- **FLAC → FLAC:** Feed existing `flac -8` archives straight into `swift-flac` to reclaim up to **29%–77% additional space** with identical `STREAMINFO` MD5s and zero PCM loss

![Archival Compression & FLAC-to-FLAC Benchmark](assets/proof_benchmark.png)

| Input | `flac -8` | `flac --lax` | `swift-flac ultra --subset` | `swift-flac ultra` (default) | vs `flac -8` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `harmonics_stereo` | 78,466 | 50,345 | 49,197 | **44,599** | -43.2% |
| `multitone_12` | 88,503 | 77,577 | 87,157 | **68,951** | -22.1% |
| `chirp_sweep` | 85,107 | 67,498 | 57,646 | **53,566** | -37.1% |
| `silence_bursts` | 6,851 | 6,673 | 2,188 | **1,530** | -77.7% |
| `pink_stereo` | 289,345 | 289,207 | 286,611 | **286,067** | -1.1% |
| `plucked_chords` | 89,549 | 82,204 | 81,491 | **77,146** | -13.9% |
| `wasted_24bit` | 208,061 | 145,149 | 141,985 | **111,472** | -46.4% |
| `white_noise` | 88,415 | 88,415 | 88,334 | **88,253** | -0.2% |
| 14 macOS sounds | 338,285 | 312,600 | 296,774 | **279,025** | -17.5% |
| **Total (22 files)** | **1,272,582** | **1,119,668** | **1,091,383** | **1,010,609** | **-20.59%** |

Reference sizes use `flac` (`59fa340`) with `-8 --no-padding` and `-8 -e -p -l 32 -r 15 --lax --no-padding`. All 44 archival outputs passed `flac -t` and bit-exact PCM equality with `flac -d` and `FFmpeg 9.0`; all 44 `--subset` outputs also passed Apple Core Audio (`afconvert`).

---

## Native macOS SwiftUI App

We didn't stop at a command-line binary. **`SwiftFLACApp`** is a native macOS SwiftUI encoder and live lossless verifier designed around Cleven's **Ardvis Dark** and Apple's native **Liquid Glass** design language: flat tonal dark surfaces, zero visual clutter, neutral monochrome chrome, 120Hz SwiftUI Canvas proof visualizations, and highest-compression **Ultra** defaults out of the box.

- **Drag & drop** WAV, **FLAC (FLAC → FLAC)**, AIFF, CAF, or ALAC/M4A files and folders
- **Automatic bit-exact verification** after every encode (`FLACDecoder` CRC-8, CRC-16, STREAMINFO MD5, and `0 LSB` sample diff)
- **Live interactive proof views:** Waveform overlay + zero-error residual, Accelerate `vDSP` FFT spectrum, and per-frame adaptive bitrate map
- **Metadata preservation** toggle for FLAC → FLAC Vorbis comments, artwork, and cuesheets
- **Built-in Proof Wave & Sample FLAC generators** so you can benchmark and verify right after launch

![SwiftFLAC macOS SwiftUI App](assets/app_preview.png)

### Build & Launch the SwiftUI App

```bash
# Run directly from SwiftPM
swift run -c release SwiftFLACApp

# Or build a standalone double-clickable macOS .app bundle
./Tools/build_app.sh
open .build/SwiftFLAC.app
```

---

## CLI Usage

By default, `swift-flac` uses **`--profile ultra`** (maximum compression), **`--accel auto`**, and **`--ml-mode auto`**. Input format is auto-detected from file magic bytes, supporting **WAV → FLAC**, **FLAC → FLAC** re-compression, and Apple Core Audio containers (AIFF, CAF, ALAC/M4A) on macOS.

```bash
# Build the release CLI
swift build -c release

# Encode WAV -> FLAC at maximum compression (default: ultra)
.build/release/swift-flac input.wav output.flac --stats --verify

# Re-compress an existing FLAC -> smaller FLAC while keeping tags & artwork
.build/release/swift-flac existing.flac smaller.flac --keep-metadata --verify --stats

# Maximum streamable-subset compression (Core Audio & hardware player friendly)
.build/release/swift-flac input.wav output.flac --subset --stats
```

| Option | Effect |
| --- | --- |
| `--profile fast\|balanced\|max\|ultra` | Compression effort (default: `ultra`). |
| `--subset` | Enforce RFC 9639 [streamable subset](https://www.rfc-editor.org/rfc/rfc9639.html#section-7) limits for broad player compatibility. |
| `--keep-metadata` | Preserve non-padding metadata blocks (Vorbis comments, artwork, cuesheets) during **FLAC → FLAC** re-encoding. |
| `--verify` | Decode the output via `FLACDecoder` and assert bit-exact PCM + MD5 equality before writing. |
| `--fixed-blocksize N` | Force 16–65,535 samples per block (subject to subset limits). |
| `--no-variable-blocksize` | Compare fixed block sizes only. |
| `--max-lpc-order 0..32` | Override max LPC order (`0` disables LPC). |
| `--max-partition-order 0..15` | Override max Rice partition order. |
| `--accel auto\|cpu\|accelerate\|metal` | Hardware backend (default: `auto`). |
| `--ml-mode auto\|off\|optimize` | Differentiable Rice-entropy optimization & adaptive ML advisor (default: `auto`). |
| `--ml-model PATH` | Load a CoreML `.mlmodelc` / `.mlpackage` advisor model (`CoreMLAdvisor`). |
| `--stats` | Print compression ratios, FLAC→FLAC delta, frame stats, and active hardware to stderr. |

---

## Swift Library API

Add `SwiftFLAC` to any Swift 6 package for zero-dependency lossless FLAC encoding, pure-Swift RFC 9639 decoding, and FLAC → FLAC re-compression:

```swift
import Foundation
import SwiftFLAC

// 1. Read WAV, FLAC, or Apple Core Audio (AIFF / CAF / ALAC)
let loaded = try AudioInputReader.read(url: inputURL)

// 2. Encode at default maximum compression (.ultra, variable blocksize, Apple Silicon accel)
let (flacData, stats) = FLACEncoder.encode(audio: loaded.audio)

// 3. Or re-encode an existing FLAC -> smaller FLAC in one call (preserving tags & artwork)
let (smallerFlac, reStats, sourceInfo) = try FLACEncoder.reencode(
    flacURL: existingFlacURL,
    preserveMetadata: true
)

// 4. Decode and cryptographically verify CRC-8, CRC-16, and STREAMINFO MD5 in pure Swift
let decoded = try FLACDecoder.decode(data: smallerFlac, verifyMD5: true)
assert(decoded.md5Verified && decoded.audio.channels == loaded.audio.channels)
```

---

## Under the Hood (Why It's So Small)

- **Apple Silicon Hardware Acceleration** ([HardwareAcceleration.swift](Sources/SwiftFLAC/HardwareAcceleration.swift), [MetalAccelerator.swift](Sources/SwiftFLAC/MetalAccelerator.swift)):
  - **Accelerate / AMX:** cached apodization windows, `vDSP_vmulD` / `vDSP_dotprD` autocorrelation, `vDSP_convD` residuals, and L1-tiled `cblas_dsyrk` / `cblas_dgemv` weighted normal equations.
  - **NEON SIMD:** `SIMD4<Int64>` exact integer LPC residuals and `SIMD4<Int32>` / `SIMD4<UInt32>` partitioned Rice/Rice2 scoring.
  - **Metal GPU:** threadgroup-SRAM-tiled 64-bit LPC residual evaluation and 256-thread cooperative partitioned Rice/Rice2 scoring in unified memory, verified 100% SHA-256 bit-identical with CPU fallback (`--accel cpu`).
- **Differentiable & ML LPC Optimization** ([MLOptimizer.swift](Sources/SwiftFLAC/MLOptimizer.swift)):
  - **Cholesky-whitened Adam:** transforms LPC coordinates via $z = L^T a$ (dropping condition number from $10^{11}$ to $1$) to directly minimize a smooth surrogate of FLAC's exact partitioned-Rice / escape negative log-likelihood, returning a converged Rice-Fisher Cholesky factor $L_W$ for Fisher-metric lattice quantization.
  - **Spectral & Stereo Change-Point Detection:** sliding-window AR error and stereo-coherence anchors fed straight into variable-blocksize DP.
  - **Pluggable `MLAdvisor` Protocol:** built-in statistical `AdaptiveMLAdvisor` plus `CoreMLAdvisor` for custom `.mlmodelc` / `.mlpackage` models running on ANE/GPU/CPU.
- **Multi-Plan Segmentation & Exact Quantization** ([FLACEncoder.swift](Sources/SwiftFLAC/FLACEncoder.swift), [LPC.swift](Sources/SwiftFLAC/LPC.swift), [SubframeEncoder.swift](Sources/SwiftFLAC/SubframeEncoder.swift)):
  - Shared thread-safe `FrameEncodingCache` re-ranks fixed plans alongside 512-grid and 256-grid variable-blocksize DP plans by actual encoded bytes, followed by partition-aware aligned splitting, disjoint boundary nudging, and unrestricted adjacent merging.
  - Combines windowed autocorrelation, Burg, exact single-pass Cholesky covariance, Tikhonov-regularized covariance, partition-aware IRLS, low-shift (`0..3`) covariance & Rice-Fisher multi-beam lattice search, and joint header+residual coordinate descent.
- **Pure-Swift RFC 9639 Decoder** ([FLACDecoder.swift](Sources/SwiftFLAC/FLACDecoder.swift)):
  - Full 4–32 bit, 1–8 channel decoding (including 33-bit stereo side subframes, wasted bits, fixed & variable block sizes, CONSTANT/VERBATIM/FIXED/LPC subframes, Rice/Rice2/escape partitions, CRC-8, CRC-16, and STREAMINFO MD5 verification).

---

## Decoder Compatibility & Verification

- **Full-range archival mode (default `ultra`):** verified bit-exact with reference `libFLAC` (`flac -t/-d`), `FFmpeg 9.0`, and `SwiftFLACDecoder`.
- **Streamable `--subset` mode:** keeps automatic non-final blocks in `192–4,608` (≤ 48 kHz) or `192–16,384` (> 48 kHz) with LPC order ≤ 12, passing Apple Core Audio (`afconvert`) alongside `libFLAC` and `FFmpeg` across all 22 benchmark files. (Note: macOS `afconvert` rejects 8-bit and 32-bit FLACs from both `swift-flac` and reference `flac`; use a full-depth decoder for 8/32-bit streams.)
- Never silently resamples, dithers, or alters bit depth.

```bash
# Run the Swift unit, GPU/CPU parity, and FLAC -> FLAC round-trip test suite
swift test -c release

# Verify arbitrary WAV files against reference flac, FFmpeg, and optionally Core Audio
python3 Tools/verify.py inputs/*.wav
python3 Tools/verify.py --profile ultra --subset --core-audio inputs/*.wav

# Regenerate all correctness proof charts and proof_report.json
swift run -c release swift-flac-proof assets
```

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo_dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo.png">
    <img alt="SwiftFLAC" src="assets/logo.png" width="128" height="128">
  </picture>
</p>

# swift-flac

**A strictly lossless RFC 9639 FLAC encoder, decoder, and native macOS SwiftUI app written in Swift — with Apple Silicon hardware acceleration (Accelerate/AMX, NEON SIMD, Metal GPU) and differentiable Rice-entropy optimization.**

The default `ultra` profile spends extra encoding time on smaller files. It fits predictors using the built-in ML optimizer and scores large candidate batches on Metal when available. Every candidate uses standard FLAC predictors, so playback needs no model or GPU. Use `--subset` for compatibility with Apple Core Audio and players that restrict block sizes.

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

## Compression benchmark

The same 22 WAV files contain 6,208,744 bytes of integer PCM. They include eight synthetic signals and 14 macOS system sounds. On an Apple M4 Pro, the default ML and automatic hardware settings produced the following results.

| Profile | Previous (`3ceab56`) | Current | Bytes saved |
| --- | ---: | ---: | ---: |
| `ultra` | 1,010,609 | **1,009,056** | 1,553 |
| `ultra --subset` | 1,091,383 | **1,085,673** | 5,710 |

The default profile used **20.71% fewer bytes** than `flac -8` and **9.88% fewer** than the exhaustive reference run. Savings depend on the audio.

| Input | `flac -8` | `flac --lax` | `ultra --subset` | `ultra` | vs `flac -8` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `harmonics_stereo` | 78,466 | 50,345 | 49,171 | **44,594** | -43.17% |
| `multitone_12` | 88,503 | 77,577 | 87,135 | **68,949** | -22.09% |
| `chirp_sweep` | 85,107 | 67,498 | 57,314 | **53,115** | -37.59% |
| `silence_bursts` | 6,851 | 6,673 | 2,160 | **1,530** | -77.67% |
| `pink_stereo` | 289,345 | 289,207 | 286,557 | **286,062** | -1.13% |
| `plucked_chords` | 89,549 | 82,204 | 81,482 | **77,133** | -13.87% |
| `wasted_24bit` | 208,061 | 145,149 | 136,895 | **110,645** | -46.82% |
| `white_noise` | 88,415 | 88,415 | 88,334 | **88,253** | -0.18% |
| 14 macOS sounds | 338,285 | 312,600 | 296,625 | **278,775** | -17.59% |
| **Total** | 1,272,582 | 1,119,668 | 1,085,673 | **1,009,056** | -20.71% |

Reference sizes use `flac` (`59fa340`) with `-8 --no-padding` and `-8 -e -p -l 32 -r 15 --lax --no-padding`. Each of the 44 Swift outputs passed native verification and `flac -t`. Decoding with `flac -d` and FFmpeg 9.0 reproduced every PCM sample. All 22 subset streams also passed Core Audio (`afconvert`).

The [earlier benchmark chart](assets/proof_benchmark.png) records the previous encoder and includes examples of FLAC-to-FLAC recompression.

---

## Native macOS SwiftUI Batch Converter App

**`SwiftFLAC`** (`com.ardhitama.swift-flac`) is a native macOS SwiftUI **batch converter to FLAC** and live lossless verifier designed around Cleven's **Ardvis Dark** and Apple's native **Liquid Glass** design language: flat tonal dark surfaces, neutral monochrome chrome, 120Hz async GPU-backed Canvas proof visualizations, and highest-compression **Ultra** defaults out of the box.

- **Batch drag & drop** WAV, **FLAC (FLAC → FLAC)**, AIFF, CAF, or ALAC/M4A files and entire album folders with off-main-thread file discovery and a live batch progress banner
- **Automatic bit-exact verification** after every encode (`FLACDecoder` CRC-8, CRC-16, STREAMINFO MD5, and `0 LSB` sample diff)
- **Live interactive proof views:** Waveform overlay + zero-error residual, Accelerate `vDSP` FFT spectrum, and per-frame adaptive bitrate map
- **Metadata preservation** toggle for FLAC → FLAC Vorbis comments, artwork, and cuesheets
- **Instruments (`xctrace`) tuned:** isolated observation scopes, O(1) per-row selection & cached batch counters, pure-SwiftUI `ArdvisSegmentedPicker`, batched async `Canvas`, and `.utility` worker QoS — cutting main-thread CPU by **54.5%**, eliminating `RBInterpolatedDisplayListContents` CPU glyph rasterization (**−100%**), and dropping UI stalls > 20 ms from **63 → 0** during active 26-file `ultra` batch encoding

![SwiftFLAC macOS SwiftUI Batch Converter](assets/app_preview.png)

### Install via Homebrew (macOS Apple Silicon)

Installs both **`SwiftFLAC.app`** (Developer ID signed, Apple notarized, stapled, and GitHub build-provenance attested, with native macOS Icon Composer Liquid Glass icon) and the **`swift-flac`** CLI:

```bash
brew trust --tap ardhitama/tap
brew tap ardhitama/tap
brew install --cask swift-flac
```

### Build from Source

```bash
# Run directly from SwiftPM
swift run -c release SwiftFLACApp

# Or build a standalone macOS .app bundle (includes bundled CLI helper)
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
| `--accel auto\|cpu\|accelerate\|metal` | `auto` uses Metal for large batches and CPU for small batches. `metal` lowers the dispatch threshold. Both fall back to CPU if Metal is unavailable. |
| `--ml-mode auto\|off\|optimize` | Differentiable Rice-entropy optimization & adaptive ML advisor (default: `auto`). |
| `--ml-model PATH` | Load a CoreML `.mlmodelc` / `.mlpackage` advisor model (`CoreMLAdvisor`). |
| `--stats` | Print compression ratios, FLAC→FLAC delta, frame stats, and the number of successful Metal batches when using a GPU backend. |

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
  - Metal computes integer LPC residuals and exact Rice/Rice2 bit costs. A 256-thread group shares the work for up to four partitions. Larger partition counts use a SIMD group per partition, or one lane per short partition. For identical quantized coefficients, the tests compare GPU cost and validity with the CPU. Floating-point model fitting can select different predictors across backends.
- **Differentiable & ML LPC Optimization** ([MLOptimizer.swift](Sources/SwiftFLAC/MLOptimizer.swift)):
  - **Cholesky-whitened Adam:** transforms LPC coordinates via $z = L^T a$ (dropping condition number from $10^{11}$ to $1$) to directly minimize a smooth surrogate of FLAC's exact partitioned-Rice / escape negative log-likelihood, returning a converged Rice-Fisher Cholesky factor $L_W$ for Fisher-metric lattice quantization.
  - **Spectral & Stereo Change-Point Detection:** sliding-window AR error and stereo-coherence anchors fed straight into variable-blocksize DP.
  - **Pluggable `MLAdvisor` Protocol:** built-in statistical `AdaptiveMLAdvisor` plus `CoreMLAdvisor` for custom `.mlmodelc` / `.mlpackage` models running on ANE/GPU/CPU.
- **Multi-Plan Segmentation & Exact Quantization** ([FLACEncoder.swift](Sources/SwiftFLAC/FLACEncoder.swift), [LPC.swift](Sources/SwiftFLAC/LPC.swift), [SubframeEncoder.swift](Sources/SwiftFLAC/SubframeEncoder.swift)):
  - `max` and `ultra` recombine frames from fixed and variable plans with a shortest-path search. It includes frame headers, sample numbers, byte alignment and CRCs. A separate search around frequent plateaus tries short subset blocks on an eight-sample grid.
  - LPC predictors with extra zero taps can store a few large initial errors as warm-up samples. Shortening trailing zero runs can save header bits. Both choices are scored with the actual residual partitions.
  - With ML enabled, `ultra` refits the selected blocks, tracks Rice cost during optimization and tries a wider range of coefficient shifts. At 16,384 samples and above, it also compares the standard scalar fit against the wider search. The smaller payload wins separately for each frame. The additional search increases encoding time.
  - Combines windowed autocorrelation, Burg, exact single-pass Cholesky covariance, Tikhonov-regularized covariance, partition-aware IRLS, low-shift (`0..3`) covariance & Rice-Fisher multi-beam lattice search, and joint header+residual coordinate descent.
- **Pure-Swift RFC 9639 Decoder** ([FLACDecoder.swift](Sources/SwiftFLAC/FLACDecoder.swift)):
  - Full 4–32 bit, 1–8 channel decoding (including 33-bit stereo side subframes, wasted bits, fixed & variable block sizes, CONSTANT/VERBATIM/FIXED/LPC subframes, Rice/Rice2/escape partitions, CRC-8, CRC-16, and STREAMINFO MD5 verification).

---

## Decoder Compatibility & Verification

- **Full-range archival mode (default `ultra`):** verified bit-exact with reference `libFLAC` (`flac -t/-d`), `FFmpeg 9.0`, and `FLACDecoder`.
- **Streamable `--subset` mode:** keeps automatic non-final blocks in `192–4,608` (≤ 48 kHz) or `192–16,384` (> 48 kHz) with LPC order ≤ 12, passing Apple Core Audio (`afconvert`) alongside `libFLAC` and `FFmpeg` across all 22 benchmark files. (Note: macOS `afconvert` rejects 8-bit and 32-bit FLACs from both `swift-flac` and reference `flac`; use a full-depth decoder for 8/32-bit streams.)
- Never silently resamples, dithers, or alters bit depth.

```bash
# Run the Swift unit, GPU/CPU parity, and FLAC -> FLAC round-trip test suite
swift test -c release

# Verify WAV files with the Swift decoder, reference flac and available external decoders
python3 Tools/verify.py inputs/*.wav
python3 Tools/verify.py --profile ultra --subset --core-audio inputs/*.wav
python3 Tools/verify.py --profile ultra --accel metal --ml-mode optimize inputs/*.wav

# Regenerate all correctness proof charts and proof_report.json
swift run -c release swift-flac-proof assets
```

---

## License

Copyright (C) 2026 Ardhitama.

`swift-flac` is **dual-licensed**:

1. **Open Source — GNU Affero General Public License v3.0 (`AGPL-3.0-only`)**: See [LICENSE](LICENSE) and [NOTICE](NOTICE) for full terms (including AGPLv3 §7(c)/(e) trademark terms for the SwiftFLAC name and icon). Any copying, modification, redistribution, incorporation into derivative works, or deployment as a network / cloud / SaaS service must comply with AGPLv3 and make complete corresponding source code available under AGPLv3.
2. **Commercial License**: Available separately from Ardhitama for closed-source / proprietary applications, commercial cloud services without AGPLv3 source disclosure, or licensed commercial datasets. Contact via [github.com/ardhitama](https://github.com/ardhitama).

**AI Training & Text/Data Mining (TDM) Opt-Out Notice:** To the fullest extent permitted by applicable law — including Article 4(3) of EU Directive 2019/790 (DSM Directive) — the copyright holder expressly reserves all rights against automated scraping, text and data mining (TDM), and training, fine-tuning, or evaluating machine learning / AI models on this repository without prior written permission. (The open-source license grant in [LICENSE](LICENSE) remains the unmodified GNU AGPLv3.)

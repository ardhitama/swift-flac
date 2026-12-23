# Changelog

All notable changes to SwiftFLAC are documented in this file.

## [1.0.4] - 2026-12-23

### Improved
- **Frame boundary search** (`FLACEncoder.swift`): `max` and `ultra` now finish by moving the boundaries of the best path in steps from 2,048 samples down to 1. Moved frames are screened, their estimates are corrected with the actual sizes of encoded frames, and only frames on the resulting shortest path are encoded. It replaces the single probe of cached frames and also runs on streams over 500,000 samples. Compared with `v1.0.3` on an Apple M4 Pro, with no file larger in any set:
  - 18 of the 22 benchmark files (the other four were not available): 488,443 to **487,902 B** in `ultra` and 541,235 to **539,691 B** in `ultra --subset`.
  - Ten 12-second music clips: 12,736,182 to **12,734,542 B** in `ultra` and 12,831,079 to **12,829,582 B** in `ultra --subset`, the latter with 39% less CPU time.
  - The 3m20s CD track: 25,976,359 to **25,972,478 B** in `ultra`, with 18% less CPU time (5,042 to 4,126 s), and 26,114,018 to **26,110,283 B** in `ultra --subset`.
- **Faster exact kernels with byte-identical output** (`RiceCoding.swift`, `LPC.swift`): the Rice search reads the residuals twice instead of once per partition order, and LPC residuals use 32-bit lanes when every prediction sum fits and unrolled widening multiplies otherwise. They cut CPU time by about 45% on a 12-second music clip before the new search is added.

### Added
- Tests for the Rice search on uneven blocks, LPC residuals around the 32-bit limit, and the boundary search on a subset sweep (22 tests).

## [1.0.3] - 2026-12-22

### Added
- **Rate-distortion precision, Box-Constrained QP & Box-Lattice quantization** (`LPC.swift`, `SubframeEncoder.swift`): closed-form $p^* \approx \frac{1}{2}\log_2(n G / 12)$ precision targeting, full legal `2...15`-bit QLP search, cyclic-CD convex Box-QP (`solveBoxQP`), and strict precision-box Cholesky/Fisher beam search (`roundWithCovarianceTopK(..., maxPrecision:)`) unlocking +1..+2 bits of QLP shift resolution at zero extra header cost.
- **Exact Partitioned Rice-EM IRLS, Geometric-Mean 128-Sample IRLS & Cholesky-Whitened Quasi-Newton L-BFGS** (`LPC.swift`, `MLOptimizer.swift`): live partitioned `1 / 2^k` EM weights, geometric-mean fine-partition IRLS, Armijo-backtracking whitened L-BFGS, and direct Fisher-metric lattice quantization of converged non-L2 models.
- **`O(1)` Prefix-Sum GLR Acoustic/Stereo Change-Point Detection & Coupled Phase-Slide Framing** (`MLOptimizer.swift`, `FLACEncoder.swift`): exact multi-channel biased-autocorrelation prefix sums locating spectral, transient, and stereo-mode shifts at 32-sample resolution, phase-locked power-of-2 partner nodes, interior split scanning, coupled phase-slide boundary shifting (`slideBoundariesOptimal`), and post-merge boundary nudging.
- **Pitch-lag non-adjacent pairs, Nyquist-preserving `[+1, +2, +1]` triples, half-LSB shift-down, and backward order truncation** inside `LPCSolver.refineQuantized`, plus 4-part `punchoutTukey` windows and `longUltraSet` (`Windows.swift`).
- **4-slot pooled Metal GPU compute buffer ring** (`MetalAccelerator.swift`), eliminating per-dispatch `MTLBuffer` allocations.

### Improved
- **New default `ultra` records everywhere** (library, CLI, and `SwiftFLAC.app`):
  - Full 3m20s 16-bit commercial CD track (`Bye Bye Bye.m4a`, `26,831,982 B` ALAC): **`25,976,359 B`** in default `ultra` (**−90,355 B** vs `v1.0.2`, **−194,627 B / −0.74%** vs `flac --lax`, **−326,281 B / −1.24%** vs `flac -8`, **−3.19%** vs ALAC) and **`26,114,018 B`** in Core-Audio-verified `ultra --subset` (**−58,316 B** vs `v1.0.2`, beating non-subset `flac --lax` by **−56,968 B / −0.22%**!).
  - 22-file benchmark: **`1,009,009 B`** in default `ultra` (**−20.71%** vs `flac -8`, **−9.88%** vs `flac --lax`, 14 macOS sounds down to **278,540 B**) and **`1,084,781 B`** in Core-Audio-verified `ultra --subset` (**−892 B** vs `v1.0.2`, **−3.12%** smaller than non-subset `flac --lax`).
  - 24-bit/48 kHz harmonic proof: **40,742 B** vs `60,662 B` `flac -8` (**−32.8%**, `0 LSB` Gen 1 & Gen 2).
- Expanded release test suite to **19/19 passing tests** including `boxQPAndLowPrecisionQuantizationAreValidAndBetterThanClip` and `whitenedLBFGSGeoMeanIRLSAndGLRChangePointsWork`.

## [1.0.2] - 2026-12-22

### Fixed
- Fixed multi-minute full-length track encoding stalling in default `ultra` mode (e.g., 3m20s 16-bit ALAC tracks dropped from ~30–40 min to **49.5 s** in `ultra` and **10.4 s** in `ultra --subset`, while remaining smaller than both `flac -8` and `flac --lax` and preserving exact 22-file short-clip benchmark totals).
- Parallelized all five serial screening/refinement loops (`estimatePlanBytes`, `splitIfSmaller`, `alignSplitsOptimal`, `nudgeBoundariesOptimal`, and `mergeAdjacentOptimal`) across all CPU cores.
- Added zero-allocation `SubframeEncoder.estimateFastBits`, flat double-buffered bounded-heap `LPCSolver.roundWithCovarianceTopK`, non-blocking Metal GPU spillover in `auto` mode, stride-aligned variable-blocksize DP, and fast stereo-channel pruning on streams > 500k samples.

### Added
- Live per-stage encode progress (`EncodeProgress`) and cooperative `CancellationError` cancellation across `FLACEncoder`, `SwiftFLAC.app` (queue row, detail view, and batch progress banner), and the `swift-flac` CLI.

## [1.0.1] - 2026-12-21

### Added
- Native Icon Composer Liquid Glass app icon (`Resources/SwiftFLAC.icon`, generated by `Tools/generate-app-icon.py`) compiled into both `Assets.car` (macOS 26 Tahoe Liquid Glass Default/Dark/Tinted/Clear) and `SwiftFLAC.icns` (macOS 15 Sequoia fallback).
- High-resolution rendered Light/Dark logos (`assets/logo.png`, `assets/logo_dark.png`).
- `NOTICE` file bundled alongside `LICENSE` inside `SwiftFLAC.app/Contents/Resources`.
- Full Apple notarization, stapling, Gatekeeper `spctl` assessment, and GitHub build-provenance attestation verification in `Tools/release.sh` (matching FanMac's release pipeline).

## [1.0.0] - 2026-12-21

### Added
- Pure-Swift RFC 9639 lossless FLAC encoder (`ultra` default) with Accelerate/AMX, NEON SIMD, Metal GPU scoring, and differentiable LPC optimization.
- Pure-Swift RFC 9639 FLAC decoder and bit-exact `FLAC → FLAC` re-encoding with metadata preservation.
- macOS SwiftUI batch converter app (`SwiftFLAC.app`, `com.ardhitama.swift-flac`) optimized via Instruments (`xcrun xctrace`: −54.5% main-thread CPU, 0 stalls > 20 ms).
- Live harmonic correctness and spectrogram proof suite (`swift-flac-proof`).
- AGPL-3.0-only + Dual Commercial licensing and Homebrew cask (`ardhitama/tap/swift-flac`).

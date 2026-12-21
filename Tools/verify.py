#!/usr/bin/env python3
"""Measure FLAC size and fail on the first integrity or PCM mismatch."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import wave

PACKAGE = Path(__file__).resolve().parents[1]


def read_pcm(path):
    with wave.open(str(path), "rb") as reader:
        count = reader.getnframes()
        width = reader.getsampwidth()
        channels = reader.getnchannels()
        pcm = reader.readframes(count)
        if count * width * channels != len(pcm):
            raise ValueError(f"Truncated PCM in {path}")
        return reader.getframerate(), channels, width, pcm


def verify(args, source, output):
    rate, channels, width, pcm = source
    with output.open("rb") as stream:
        header = stream.read(42)
    info = int.from_bytes(header[18:26], "big")
    actual = (info >> 44, ((info >> 41) & 7) + 1, ((info >> 36) & 31) + 1, info & ((1 << 36) - 1))
    if actual != (rate, channels, width * 8, len(pcm) // (width * channels)):
        raise ValueError(f"STREAMINFO mismatch in {output.name}")

    subprocess.run([args.flac, "-ts", output], check=True)
    if not pcm:
        return
    sign = "unsigned" if width == 1 else "signed"
    decoded = subprocess.check_output([args.flac, "-dcs", "--force-raw-format", "--endian=little",
                                       f"--sign={sign}", output])
    if decoded != pcm:
        raise ValueError(f"flac PCM mismatch in {output.name}")
    if args.ffmpeg:
        fmt = "u8" if width == 1 else f"s{width * 8}le"
        decoded = subprocess.check_output([args.ffmpeg, "-v", "error", "-xerror", "-i", output,
                                           "-f", fmt, "-"])
        if decoded != pcm:
            raise ValueError(f"FFmpeg PCM mismatch in {output.name}")
    if args.core_audio:
        wav = output.with_suffix(".wav")
        fmt = "UI8" if width == 1 else f"LEI{width * 8}"
        subprocess.run(["afconvert", output, "-d", fmt, "-f", "WAVE", wav], check=True)
        if read_pcm(wav) != source:
            raise ValueError(f"Core Audio PCM mismatch in {output.name}")
        wav.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", nargs="+", type=Path)
    parser.add_argument("--encoder", default=PACKAGE / ".build/release/swift-flac")
    local = PACKAGE.parent / "flac/build/src/flac/flac"
    parser.add_argument("--flac", default=os.getenv("FLAC_BIN", local if local.exists() else "flac"))
    parser.add_argument("--ffmpeg", default=shutil.which("ffmpeg"), help="also verify with FFmpeg (auto-detected)")
    parser.add_argument("--core-audio", action="store_true", help="also verify with macOS afconvert")
    parser.add_argument("--subset", action="store_true")
    parser.add_argument("--accel", choices=["auto", "cpu", "accelerate", "metal"], default="auto")
    parser.add_argument("--ml-mode", choices=["auto", "off", "optimize"], default="auto")
    parser.add_argument("--profile", action="append", choices=["fast", "balanced", "max", "ultra"])
    args = parser.parse_args()
    profiles = args.profile or ["ultra"]
    totals = [0] * (1 + len(profiles))
    decoders = ["SwiftFLAC", "flac"]
    if args.ffmpeg:
        decoders.append("FFmpeg")
    if args.core_audio:
        decoders.append("Core Audio")
    print("Decoders", ", ".join(decoders))
    print("WAV", "PCM", *profiles, sep="\t")
    with tempfile.TemporaryDirectory() as directory:
        for path in args.files:
            source = read_pcm(path)
            sizes = [len(source[-1])]
            for profile in profiles:
                output = Path(directory) / f"{path.stem}-{profile}.flac"
                cmd = [args.encoder, path, output, "--profile", profile, "--verify",
                       "--accel", args.accel, "--ml-mode", args.ml_mode]
                if args.subset:
                    cmd.append("--subset")
                subprocess.run(cmd, check=True)
                verify(args, source, output)
                sizes.append(output.stat().st_size)
                output.unlink()
            print(path.name, *sizes, sep="\t", flush=True)
            totals = [a + b for a, b in zip(totals, sizes)]
    print("Total", *totals, sep="\t")


if __name__ == "__main__":
    main()
